#include "hop.h"
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/tcp.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static int fd, io_error;
static const HopNode *node;
static int received, answered, response, publication;
static uint8_t request_from[32], request_id[32];

static int write_all(const void *data, size_t len) {
  const uint8_t *p = data;
  while (len) {
    ssize_t n = send(fd, p, len, 0);
    if (n < 0 && errno == EINTR)
      continue;
    if (n <= 0)
      return 0;
    p += n;
    len -= (size_t)n;
  }
  return 1;
}

static int read_all(void *data, size_t len) {
  uint8_t *p = data;
  while (len) {
    ssize_t n = recv(fd, p, len, 0);
    if (n < 0 && errno == EINTR)
      continue;
    if (n <= 0)
      return 0;
    p += n;
    len -= (size_t)n;
  }
  return 1;
}

static void forward(void *ctx, uint64_t link, const uint8_t *data, size_t len) {
  (void)ctx;
  (void)link;
  if (len > 1024 * 1024) {
    io_error = 1;
    return;
  }
  uint32_t size = htonl((uint32_t)len);
  if (!write_all(&size, sizeof(size)) || !write_all(data, len))
    io_error = 1;
}

static bool on_message(void *ctx, const uint8_t *id, const uint8_t *from,
                       const char *type, const uint8_t *body, size_t len,
                       uint8_t hops, uint64_t created) {
  (void)ctx;
  (void)id;
  (void)from;
  (void)type;
  (void)hops;
  (void)created;
  if (len == 12 && memcmp(body, "interop-test", 12) == 0)
    received = 1;
  return true;
}

#if HOP_ABI_VERSION >= 7
static bool on_request(void *ctx, const uint8_t *from, const uint8_t *id,
                       const char *service, const char *method,
                       const uint8_t *args, size_t len) {
#else
static void on_request(void *ctx, const uint8_t *from, const uint8_t *id,
                       const char *service, const char *method,
                       const uint8_t *args, size_t len) {
#endif
  (void)ctx;
  if (strcmp(service, "interop") == 0 && strcmp(method, "echo") == 0 &&
      len == 4 && memcmp(args, "ping", 4) == 0) {
    memcpy(request_from, from, 32);
    memcpy(request_id, id, 32);
    answered = 1;
  }
#if HOP_ABI_VERSION >= 7
  return true;
#endif
}

static bool on_response(void *ctx, const uint8_t *from, const uint8_t *id,
                        uint16_t status, const uint8_t *body, size_t len) {
  (void)ctx;
  (void)from;
  (void)id;
  if (status == 200 && len == 4 && memcmp(body, "pong", 4) == 0)
    response = 1;
  return true;
}

#if HOP_ABI_VERSION >= 6
static bool on_publication(void *ctx, const uint8_t *id, const char *path,
                           const uint8_t *sender, const uint8_t *body,
                           size_t len) {
  (void)ctx;
  (void)id;
  (void)sender;
  if (strcmp(path, "interop") == 0 && len == 4 && memcmp(body, "post", 4) == 0)
    publication = 1;
  return true;
}
#endif

int main(int argc, char **argv) {
  if (argc != 5)
    return 2;
  int sender = atoi(argv[1]), listener = atoi(argv[2]), port = atoi(argv[3]);
  int channel = atoi(argv[4]);
  if (listener >= 0) {
    fd = accept(listener, NULL, NULL);
    close(listener);
  } else {
    fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (fd < 0 || connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0)
      return 2;
  }
  if (fd < 0)
    return 2;
  int nodelay = 1;
  if (setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay)) != 0)
    return 2;
  const uint8_t secret[32] = {0x60};
  node = hop_node_open(":memory:", NULL, 0, secret, sizeof(secret));
  uint8_t address[32], peer[32], msg_id[32] = {0};
  // From ABI 8 hop_node_address is the post-quantum address, which an older
  // peer cannot use. Both sides trade the routing key, as an old peer learns it
  // from the mesh.
#if HOP_ABI_VERSION >= 8
  if (!node || !hop_node_legacy_address(node, address))
#else
  if (!node || !hop_node_address(node, address))
#endif
    return 2;
  if (!write_all(address, 32) || !read_all(peer, 32))
    return 2;
  uint64_t now = (uint64_t)time(NULL) * 1000;
  hop_node_tick(node, now);
  if (!hop_publish_prekey(node))
    return 2;
  hop_link_up(node, 1, sender ? HopLinkRole_Dialer : HopLinkRole_Acceptor);
  int sent = 0, service_sent = 0, subscribed = 0, hosted = 0, published = 0;
  bool delivered = false;
#if HOP_ABI_VERSION >= 6
  if (channel && sender)
    hosted =
        hop_hps_register(node, "interop", HopHpsKind_Channel, HopHpsAccess_Open,
                         HopHpsVisibility_Private, NULL, 0, NULL);
#else
  if (channel)
    return 2;
#endif
  for (int step = 0; step < 600 && !io_error; step++) {
    if (step % 100 == 0)
      fprintf(stderr, "peer %s: step %d\n", sender ? "sender" : "receiver",
              step);
    hop_drain_outgoing(node, forward, NULL);
    // A zero-length record ends each step, so both peers tick in lockstep.
    uint32_t barrier = 0;
    if (!write_all(&barrier, sizeof(barrier))) {
      io_error = 1;
      break;
    }
    for (;;) {
      uint32_t size;
      if (!read_all(&size, sizeof(size))) {
        io_error = 1;
        break;
      }
      size = ntohl(size);
      if (!size)
        break;
      if (size > 1024 * 1024) {
        io_error = 1;
        break;
      }
      uint8_t *buf = malloc(size);
      if (!buf || !read_all(buf, size)) {
        free(buf);
        io_error = 1;
        break;
      }
      hop_bytes_received(node, 1, buf, size);
      free(buf);
    }
    now += 100;
    hop_node_tick(node, now);
    if (sender && step > 60 && !sent)
      sent =
          hop_send_message(node, peer, "text/plain",
                           (const uint8_t *)"interop-test", 12, true, msg_id);
    if (sender && step > 100 && !service_sent)
      service_sent = hop_send_service_request(node, peer, "interop", "echo",
                                              (const uint8_t *)"ping", 4, NULL);
    hop_poll_inbox(node, on_message, NULL);
    hop_poll_service_requests(node, on_request, NULL);
    if (answered == 1) {
      if (hop_send_service_response(node, request_from, request_id, 200,
                                    (const uint8_t *)"pong", 4))
        answered = 2;
    }
    hop_poll_service_responses(node, on_response, NULL);
    if (sent)
      hop_message_status(node, msg_id, NULL, &delivered, NULL, NULL);
#if HOP_ABI_VERSION >= 6
    if (channel && !sender && step > 60 && !subscribed)
      subscribed = hop_hps_subscribe(node, peer, "interop", NULL);
    if (channel && sender && hosted && step > 200 && !published)
      published =
          hop_hps_publish(node, "interop", (const uint8_t *)"post", 4, NULL);
    if (channel)
      hop_poll_hps_messages(node, on_publication, NULL);
#endif
  }
  printf("{\"sent\":%d,\"service_sent\":%d,\"message\":%d,\"ack\":%d,"
         "\"service\":%d,\"channel\":%d,\"hosted\":%d,\"published\":%d,"
         "\"subscribed\":%d,\"io_error\":%d}\n",
         sent, service_sent, received, delivered ? 1 : 0, response, publication,
         hosted, published, subscribed, io_error);
  hop_node_free(node);
  close(fd);
  return io_error ? 2 : 0;
}
