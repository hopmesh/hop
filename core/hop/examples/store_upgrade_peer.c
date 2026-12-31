// Peer for store_upgrade.sh, compiled once against the previous release and
// once against the tree. `prepare` writes two databases holding an established
// session and one undelivered message each way. `replay` opens one database and
// exchanges packets with the other peer over an inherited socket in lockstep:
// drain, send a zero length barrier, read up to the peer's barrier, tick, poll.
#include "hop.h"
#include <arpa/inet.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static int io_error;
static int setup_a, setup_b, queued, sealed;
static const uint8_t secret_a[32] = {0x60};
static const uint8_t secret_b[32] = {0x61};
static const uint8_t wrong_secret[32] = {0x62};

static bool on_message(void *ctx, const uint8_t *id, const uint8_t *from,
                       const char *type, const uint8_t *body, size_t len,
                       uint8_t hops, uint64_t created) {
  (void)ctx;
  (void)id;
  (void)from;
  (void)type;
  (void)hops;
  (void)created;
  if (len == 7 && memcmp(body, "setup-a", 7) == 0)
    setup_a++;
  if (len == 7 && memcmp(body, "setup-b", 7) == 0)
    setup_b++;
  if (len == 6 && memcmp(body, "queued", 6) == 0)
    queued++;
  if (len == 6 && memcmp(body, "sealed", 6) == 0)
    sealed++;
  return true;
}

static void transfer(void *ctx, uint64_t link, const uint8_t *data,
                     size_t len) {
  (void)link;
  hop_bytes_received(ctx, 1, data, len);
}

static void pump(const struct HopNode *a, const struct HopNode *b,
                 uint64_t *now) {
  hop_drain_outgoing(a, transfer, (void *)b);
  hop_drain_outgoing(b, transfer, (void *)a);
  *now += 100;
  hop_node_tick(a, *now);
  hop_node_tick(b, *now);
  hop_poll_inbox(a, on_message, NULL);
  hop_poll_inbox(b, on_message, NULL);
}

static int send_message(const struct HopNode *node, const uint8_t peer[32],
                        const char *body) {
  return hop_send_message(node, peer, "text/plain", (const uint8_t *)body,
                          strlen(body), true, NULL);
}

static int prepare(const char *a_path, const char *b_path,
                   const char *address_path) {
  const struct HopNode *a = hop_node_open(a_path, secret_a, 32, NULL, 0);
  const struct HopNode *b = hop_node_open(b_path, secret_b, 32, NULL, 0);
  uint8_t aa[32], ba[32], kept[32];
  if (!a || !b || !hop_node_is_persistent(a) || !hop_node_is_persistent(b))
    return 2;
  // From ABI 8 a peer is reached through its contact code, and the routing key
  // an upgrade must keep is the legacy address.
#if HOP_ABI_VERSION >= 8
  static char code_a[8192], code_b[8192];
  uintptr_t len_a = hop_node_contact_code(a, code_a, sizeof(code_a) - 1);
  uintptr_t len_b = hop_node_contact_code(b, code_b, sizeof(code_b) - 1);
  if (!len_a || len_a >= sizeof(code_a) || !len_b || len_b >= sizeof(code_b) ||
      !hop_learn_contact_code(b, code_a, aa) ||
      !hop_learn_contact_code(a, code_b, ba) ||
      !hop_node_legacy_address(a, kept))
    return 2;
#else
  if (!hop_node_address(a, aa) || !hop_node_address(b, ba) ||
      !hop_node_address(a, kept))
    return 2;
#endif
  FILE *f = fopen(address_path, "wb");
  if (!f || fwrite(kept, 1, 32, f) != 32 || fclose(f))
    return 2;
  uint64_t now = (uint64_t)time(NULL) * 1000;
  hop_node_tick(a, now);
  hop_node_tick(b, now);
  if (!hop_publish_prekey(a) || !hop_publish_prekey(b))
    return 2;
  hop_link_up(a, 1, HopLinkRole_Dialer);
  hop_link_up(b, 1, HopLinkRole_Acceptor);
  for (int i = 0; i < 100; i++)
    pump(a, b, &now);
  if (!send_message(a, ba, "setup-a"))
    return 2;
  for (int i = 0; i < 100 && !setup_a; i++)
    pump(a, b, &now);
  if (!setup_a || !send_message(b, aa, "setup-b"))
    return 2;
  for (int i = 0; i < 100 && !setup_b; i++)
    pump(a, b, &now);
  if (!setup_b)
    return 2;
  hop_link_down(a, 1);
  hop_link_down(b, 1);
  if (!send_message(a, ba, "queued") || !send_message(b, aa, "sealed"))
    return 2;
  hop_node_free(a);
  hop_node_free(b);
  puts("previous: established session and submitted two undelivered messages");
  return 0;
}

static int write_all(int fd, const void *data, size_t len) {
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
static int read_all(int fd, void *data, size_t len) {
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
  (void)link;
  int fd = *(int *)ctx;
  if (len > 1024 * 1024) {
    io_error = 1;
    return;
  }
  uint32_t size = htonl((uint32_t)len);
  if (!write_all(fd, &size, sizeof(size)) || !write_all(fd, data, len))
    io_error = 1;
}

static int replay(const char *path, int fd, int is_a, const char *address_path,
                  int wrong) {
  const uint8_t *secret = is_a ? (wrong ? wrong_secret : secret_a) : secret_b;
  const struct HopNode *node = hop_node_open(path, secret, 32, NULL, 0);
  uint8_t address[32], expected[32];
  // From ABI 8 hop_node_address is the post-quantum address. What an upgrade
  // must keep is the routing key the previous release called the address.
#if HOP_ABI_VERSION >= 8
  if (!node || !hop_node_is_persistent(node) ||
      !hop_node_legacy_address(node, address))
#else
  if (!node || !hop_node_is_persistent(node) ||
      !hop_node_address(node, address))
#endif
    return 2;
  int same = 1;
  if (is_a) {
    FILE *f = fopen(address_path, "rb");
    if (!f || fread(expected, 1, 32, f) != 32 || fclose(f))
      return 2;
    same = memcmp(address, expected, 32) == 0;
  }
  uint32_t dropped = hop_node_rehydrate_dropped(node);
  uint64_t now = (uint64_t)time(NULL) * 1000;
  hop_node_tick(node, now);
  hop_link_up(node, 1, is_a ? HopLinkRole_Dialer : HopLinkRole_Acceptor);
  for (int step = 0; step < 500 && !io_error; step++) {
    hop_drain_outgoing(node, forward, &fd);
    uint32_t barrier = 0;
    if (!write_all(fd, &barrier, sizeof(barrier))) {
      io_error = 1;
      break;
    }
    for (;;) {
      uint32_t size;
      if (!read_all(fd, &size, sizeof(size))) {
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
      if (!buf || !read_all(fd, buf, size)) {
        free(buf);
        io_error = 1;
        break;
      }
      hop_bytes_received(node, 1, buf, size);
      free(buf);
    }
    now += 100;
    hop_node_tick(node, now);
    hop_poll_inbox(node, on_message, NULL);
  }
  printf("{\"address\":%d,\"dropped\":%u,\"sealed\":%d,\"queued\":%d,\"io_"
         "error\":%d}\n",
         same, dropped, sealed, queued, io_error);
  hop_node_free(node);
  return io_error ? 2 : 0;
}

int main(int argc, char **argv) {
  if (argc == 5 && strcmp(argv[1], "prepare") == 0)
    return prepare(argv[2], argv[3], argv[4]);
  if (argc == 7 && strcmp(argv[1], "replay") == 0)
    return replay(argv[2], atoi(argv[3]), atoi(argv[4]), argv[5],
                  atoi(argv[6]));
  return 2;
}
