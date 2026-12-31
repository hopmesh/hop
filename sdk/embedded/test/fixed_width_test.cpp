#include "Hop.h"

#include <algorithm>
#include <array>
#include <cassert>
#include <cstdint>
#include <cstring>
#include <stdexcept>
#include <string>
#include <vector>

namespace {

uintptr_t fake_node_storage = 1;

int abi_calls = 0;
int new_calls = 0;
int with_secret_calls = 0;
int free_calls = 0;
int tick_calls = 0;
int prekey_calls = 0;
int message_send_calls = 0;
int secured_calls = 0;
int service_request_send_calls = 0;
int service_response_send_calls = 0;
int inbox_poll_calls = 0;
int service_request_poll_calls = 0;
int service_response_poll_calls = 0;
int drain_calls = 0;
int link_up_calls = 0;
int bytes_received_calls = 0;
int link_down_calls = 0;
int address_calls = 0;
int secret_calls = 0;
int relay_add_calls = 0;
int relay_next_calls = 0;
int relay_report_calls = 0;
int relay_pool_size_calls = 0;

// §19 relay pool: the fake pool the stubs below operate on (PLAT-003).
struct FakeRelay {
  std::string url;
  bool configured;
  bool failed;
};

std::vector<FakeRelay> relay_pool;
bool last_relay_report_ok = false;

bool mock_secured = true;
bool emit_message = false;
bool emit_service_request = false;
bool emit_service_response = false;
bool message_was_accepted = false;
uint64_t last_tick_ms = 0;

std::array<uint8_t, hop::kIdSize> last_message_dst = {};
std::array<uint8_t, hop::kIdSize> emitted_response_correlation = {};
std::array<uint8_t, hop::kIdSize> last_response_to = {};
std::array<uint8_t, hop::kIdSize> last_response_request_id = {};
uint16_t last_response_status = 0;
std::vector<uint8_t> last_response_body;

template <size_t N> void fillBytes(uint8_t (&bytes)[N], uint8_t value) {
  std::fill(bytes, bytes + N, value);
}

// What libhop holds until the host is done with it. A queued row is offered on
// every poll until the sink returns true (or, for a request, a reply accepts
// it).
struct FakeRequest {
  uint8_t id;
  std::string service;
  std::string body;
};
struct FakeResponse {
  uint8_t id;
  uint16_t status;
  std::string body;
};
std::vector<FakeRequest> queued_requests;
std::vector<FakeResponse> queued_responses;
std::vector<std::pair<uint16_t, std::string>> sent_replies;
std::vector<std::string> learned_codes;
uint8_t next_request_id = 0xb2;
size_t max_reply_bytes = 1024;

void dropRequest(uint8_t id) {
  queued_requests.erase(
      std::remove_if(queued_requests.begin(), queued_requests.end(),
                     [id](const FakeRequest &r) { return r.id == id; }),
      queued_requests.end());
}

bool allBytes(const std::array<uint8_t, hop::kIdSize> &bytes, uint8_t value) {
  return std::all_of(bytes.begin(), bytes.end(), [value](uint8_t byte) { return byte == value; });
}

bool bodyEquals(const std::vector<uint8_t> &body, const char *expected) {
  return std::string(body.begin(), body.end()) == expected;
}

} // namespace

extern "C" {

uint32_t hop_abi_version(void) {
  ++abi_calls;
  return HOP_EMBEDDED_ABI_VERSION;
}

const HopNode *hop_node_new(void) {
  ++new_calls;
  return reinterpret_cast<const HopNode *>(&fake_node_storage);
}

const HopNode *hop_node_with_secret(const uint8_t *, uintptr_t) {
  ++with_secret_calls;
  return reinterpret_cast<const HopNode *>(&fake_node_storage);
}

void hop_node_free(const HopNode *) { ++free_calls; }

bool hop_node_address(const HopNode *, uint8_t *out) {
  ++address_calls;
  std::memset(out, 1, hop::kIdSize);
  return true;
}

bool hop_node_legacy_address(const HopNode *, uint8_t *) { return false; }
bool hop_node_resolve_address(const HopNode *, const uint8_t *, uint8_t *) {
  return false;
}
uintptr_t hop_node_contact_code(const HopNode *, char *, uintptr_t) {
  return 0;
}
bool hop_learn_contact_code(const HopNode *, const char *code, uint8_t *out) {
  if (std::strncmp(code, "hop2:", 5) != 0) {
    return false;
  }
  learned_codes.push_back(code);
  std::memset(out, 0x66, hop::kIdSize);
  return true;
}
bool hop_poll_identity_events(const HopNode *,
                              void (*)(void *, const uint8_t *, const char *,
                                       const uint8_t *, const uint8_t *,
                                       const uint8_t *, const uint8_t *,
                                       const uint8_t *, const uint8_t *),
                              void *) {
  return false;
}
bool hop_accept_identity_event(const HopNode *, const uint8_t *) {
  return false;
}

uintptr_t hop_node_secret(const HopNode *, uint8_t *out) {
  ++secret_calls;
  std::memset(out, 2, hop::kIdSize);
  return hop::kIdSize;
}

void hop_node_set_name(const HopNode *, const char *) {}

void hop_node_tick(const HopNode *, uint64_t now_ms) {
  ++tick_calls;
  last_tick_ms = now_ms;
}

bool hop_publish_prekey(const HopNode *) {
  ++prekey_calls;
  return true;
}

bool hop_send_message(const HopNode *, const uint8_t *dst, const char *, const uint8_t *,
                      uintptr_t, bool, uint8_t *out_id) {
  ++message_send_calls;
  std::copy(dst, dst + hop::kIdSize, last_message_dst.begin());
  std::memset(out_id, 0xa1, hop::kIdSize);
  return true;
}

bool hop_is_secured(const HopNode *, const uint8_t *) {
  ++secured_calls;
  return mock_secured;
}

void hop_poll_inbox(const HopNode *,
                    bool (*sink)(void *, const uint8_t *, const uint8_t *, const char *,
                                 const uint8_t *, uintptr_t, uint8_t, uint64_t),
                    void *ctx) {
  ++inbox_poll_calls;
  if (!emit_message) {
    return;
  }
  emit_message = false;
  uint8_t inbox_id[hop::kIdSize];
  uint8_t from[hop::kIdSize];
  char content_type[] = "text/plain";
  uint8_t body[] = {'h', 'e', 'l', 'l', 'o'};
  fillBytes(inbox_id, 0x11);
  fillBytes(from, 0x22);
  message_was_accepted = sink(ctx, inbox_id, from, content_type, body, sizeof(body), 7,
                              1700000000123ULL);
  std::memset(inbox_id, 0, sizeof(inbox_id));
  std::memset(from, 0, sizeof(from));
  std::memset(content_type, 0, sizeof(content_type));
  std::memset(body, 0, sizeof(body));
}

void hop_subscribe(const HopNode *, const char *) {}

bool hop_send_service_request(const HopNode *, const uint8_t *, const char *, const char *,
                              const uint8_t *, uintptr_t, uint8_t *out_id) {
  ++service_request_send_calls;
  std::memset(out_id, next_request_id, hop::kIdSize);
  return true;
}

bool hop_send_service_response(const HopNode *, const uint8_t *to,
                               const uint8_t *for_request_id, uint16_t status,
                               const uint8_t *body, uintptr_t body_len) {
  if (body_len > max_reply_bytes) {
    return false;
  }
  ++service_response_send_calls;
  sent_replies.push_back(std::make_pair(
      status,
      body_len == 0 ? std::string() : std::string(body, body + body_len)));
  dropRequest(for_request_id[0]);
  std::copy(to, to + hop::kIdSize, last_response_to.begin());
  std::copy(for_request_id, for_request_id + hop::kIdSize,
            last_response_request_id.begin());
  last_response_status = status;
  if (body_len == 0) {
    last_response_body.clear();
  } else {
    last_response_body.assign(body, body + body_len);
  }
  return true;
}

void hop_poll_service_requests(const HopNode *,
                               bool (*sink)(void *, const uint8_t *, const uint8_t *, const char *,
                                            const char *, const uint8_t *, uintptr_t),
                               void *ctx) {
  ++service_request_poll_calls;
  const std::vector<FakeRequest> offered = queued_requests;
  for (const FakeRequest &row : offered) {
    uint8_t from[hop::kIdSize];
    uint8_t request_id[hop::kIdSize];
    fillBytes(from, 0x33);
    fillBytes(request_id, row.id);
    if (sink(ctx, from, request_id, row.service.c_str(), "reserve",
             reinterpret_cast<const uint8_t *>(row.body.data()),
             row.body.size())) {
      dropRequest(row.id);
    }
  }
  if (!emit_service_request) {
    return;
  }
  emit_service_request = false;
  uint8_t from[hop::kIdSize];
  uint8_t request_id[hop::kIdSize];
  char service[] = "weather";
  char method[] = "report";
  uint8_t body[] = {'7', '2', 'F'};
  fillBytes(from, 0x33);
  fillBytes(request_id, 0x44);
  sink(ctx, from, request_id, service, method, body, sizeof(body));
  std::memset(from, 0, sizeof(from));
  std::memset(request_id, 0, sizeof(request_id));
  std::memset(service, 0, sizeof(service));
  std::memset(method, 0, sizeof(method));
  std::memset(body, 0, sizeof(body));
}

void hop_poll_service_responses(const HopNode *,
                                 bool (*sink)(void *, const uint8_t *, const uint8_t *, uint16_t,
                                              const uint8_t *, uintptr_t),
                                 void *ctx) {
  ++service_response_poll_calls;
  const std::vector<FakeResponse> offered = queued_responses;
  for (const FakeResponse &row : offered) {
    uint8_t from[hop::kIdSize];
    uint8_t correlation_id[hop::kIdSize];
    fillBytes(from, 0x55);
    fillBytes(correlation_id, row.id);
    if (sink(ctx, from, correlation_id, row.status,
             reinterpret_cast<const uint8_t *>(row.body.data()),
             row.body.size())) {
      const uint8_t id = row.id;
      queued_responses.erase(
          std::remove_if(queued_responses.begin(), queued_responses.end(),
                         [id](const FakeResponse &r) { return r.id == id; }),
          queued_responses.end());
    }
  }
  if (!emit_service_response) {
    return;
  }
  emit_service_response = false;
  uint8_t from[hop::kIdSize];
  uint8_t correlation_id[hop::kIdSize];
  uint8_t body[] = {'s', 't', 'o', 'r', 'e', 'd'};
  fillBytes(from, 0x55);
  std::copy(emitted_response_correlation.begin(), emitted_response_correlation.end(),
            correlation_id);
  sink(ctx, from, correlation_id, 202, body, sizeof(body));
  std::memset(from, 0, sizeof(from));
  std::memset(correlation_id, 0, sizeof(correlation_id));
  std::memset(body, 0, sizeof(body));
}

bool hop_accept_service_response(const HopNode *, const uint8_t *request_id) {
  return request_id != nullptr;
}

bool hop_accept_service_request(const HopNode *, const uint8_t *request_id) {
  return request_id != nullptr;
}

bool hop_reject_service_request(const HopNode *, const uint8_t *request_id) {
  return request_id != nullptr;
}

bool hop_node_is_encrypted(const HopNode *) {
  return false;
}

void hop_link_up(const HopNode *, uint64_t, uint32_t) { ++link_up_calls; }

void hop_bytes_received(const HopNode *, uint64_t, const uint8_t *, uintptr_t) {
  ++bytes_received_calls;
}

void hop_link_down(const HopNode *, uint64_t) { ++link_down_calls; }

void hop_drain_outgoing(const HopNode *, void (*)(void *, uint64_t, const uint8_t *, uintptr_t),
                        void *) {
  ++drain_calls;
}

uintptr_t hop_address_to_base58(const uint8_t *, char *out, uintptr_t out_cap) {
  if (out_cap < 2) {
    return 0;
  }
  out[0] = '1';
  out[1] = '\0';
  return 1;
}

bool hop_address_from_base58(const char *text, uint8_t *out) {
  if (std::strcmp(text, "invalid") == 0) {
    return false;
  }
  std::memset(out, 3, hop::kIdSize);
  return true;
}

// §19 relay pool. A miniature stand-in for the Rust pool: enough policy (a
// failed endpoint yields to a healthy one, everything failed means nothing to
// dial) to prove the WRAPPER marshals the calls, which is the layer under test
// here. The real backoff and eviction policy is proven in hop-core.
bool hop_relay_add(const HopNode *, const char *url, bool configured) {
  ++relay_add_calls;
  if (url == nullptr || relay_pool.size() >= 4) {
    return false;
  }
  relay_pool.push_back(FakeRelay{std::string(url), configured, false});
  return true;
}

uintptr_t hop_relay_next(const HopNode *, char *out, uintptr_t out_cap) {
  ++relay_next_calls;
  for (const FakeRelay &relay : relay_pool) {
    if (relay.failed) {
      continue;
    }
    if (out == nullptr || relay.url.size() + 1 > out_cap) {
      return 0;
    }
    std::copy(relay.url.begin(), relay.url.end(), out);
    out[relay.url.size()] = '\0';
    return static_cast<uintptr_t>(relay.url.size());
  }
  return 0;
}

void hop_relay_report(const HopNode *, const char *url, bool ok) {
  ++relay_report_calls;
  last_relay_report_ok = ok;
  for (FakeRelay &relay : relay_pool) {
    if (url != nullptr && relay.url == url) {
      relay.failed = !ok;
    }
  }
}

uintptr_t hop_relay_pool_size(const HopNode *, uintptr_t *out_available) {
  ++relay_pool_size_calls;
  if (out_available != nullptr) {
    uintptr_t available = 0;
    for (const FakeRelay &relay : relay_pool) {
      if (!relay.failed) {
        ++available;
      }
    }
    *out_available = available;
  }
  return static_cast<uintptr_t>(relay_pool.size());
}

} // extern "C"

namespace {

void testClockGateAndRecovery() {
  hop::Hop node;
  assert(node.begin());
  assert(node.initialized());
  assert(!node.ready());
  assert(node.clockStatus() == hop::ClockStatus::WaitingForSync);

  const int ticks_before = tick_calls;
  const int prekeys_before = prekey_calls;
  const int drains_before = drain_calls;
  uint8_t address[hop::kIdSize] = {};

  assert(node.tick(100) == hop::ClockStatus::WaitingForSync);
  assert(node.sendMessage(address, "text/plain", nullptr, 0).status ==
         hop::OperationStatus::ClockNotReady);
  assert(node.sendServiceRequest(address, "weather", "get", nullptr, 0).status ==
         hop::OperationStatus::ClockNotReady);
  assert(node.sendServiceResponse(address, address, 200, nullptr, 0) ==
         hop::OperationStatus::ClockNotReady);
  assert(node.linkUp(1, hop::LinkRole::Dialer) == hop::OperationStatus::ClockNotReady);
  assert(node.bytesReceived(1, nullptr, 0) == hop::OperationStatus::ClockNotReady);
  assert(tick_calls == ticks_before);
  assert(prekey_calls == prekeys_before);
  assert(drain_calls == drains_before);
  assert(message_send_calls == 0);
  assert(service_request_send_calls == 0);
  assert(service_response_send_calls == 0);
  assert(link_up_calls == 0);
  assert(bytes_received_calls == 0);

  assert(node.synchronizeClock(1, 100) == hop::ClockStatus::Implausible);
  assert(!node.ready());
  assert(node.tick(200) == hop::ClockStatus::Implausible);
  assert(tick_calls == ticks_before);

  constexpr uint64_t epoch = 1700000000000ULL;
  assert(node.synchronizeClock(epoch, 200) == hop::ClockStatus::Ready);
  assert(node.ready());
  assert(tick_calls == ticks_before + 1);
  assert(prekey_calls == prekeys_before + 1);
  assert(last_tick_ms == epoch);

  assert(node.tick(350) == hop::ClockStatus::Ready);
  assert(last_tick_ms == epoch + 150);
  assert(drain_calls == drains_before + 1);

  const int ticks_before_regression = tick_calls;
  assert(node.synchronizeClock(epoch - 1, 400) == hop::ClockStatus::Regressed);
  assert(!node.ready());
  assert(node.tick(450) == hop::ClockStatus::Regressed);
  assert(tick_calls == ticks_before_regression);
  assert(node.sendMessage(address, "text/plain", nullptr, 0).status ==
         hop::OperationStatus::ClockNotReady);

  assert(node.synchronizeClock(epoch + 500, 500) == hop::ClockStatus::Ready);
  assert(node.ready());

  uint64_t provider_epoch = epoch + 500;
  bool provider_available = true;
  node.setUnixTimeProvider([&provider_epoch, &provider_available](uint64_t &out) {
    if (!provider_available) {
      return false;
    }
    out = provider_epoch;
    return true;
  });
  assert(node.tick(500) == hop::ClockStatus::Ready);
  for (uint32_t monotonic_ms = 510; monotonic_ms <= 1500; monotonic_ms += 10) {
    assert(node.tick(monotonic_ms) == hop::ClockStatus::Ready);
  }
  const int ticks_before_stale = tick_calls;
  assert(node.tick(1510) == hop::ClockStatus::Stale);
  assert(tick_calls == ticks_before_stale);
  provider_available = false;
  assert(node.tick(1600) == hop::ClockStatus::Stale);
  assert(tick_calls == ticks_before_stale);
  provider_available = true;
  provider_epoch = epoch + 3000;
  assert(node.tick(1600) == hop::ClockStatus::Ready);
  assert(last_tick_ms == provider_epoch);

  provider_epoch = epoch + 2000;
  assert(node.tick(1700) == hop::ClockStatus::Regressed);
  assert(!node.ready());
  provider_epoch = epoch + 3100;
  assert(node.tick(1700) == hop::ClockStatus::Ready);
}

void testMonotonicRolloverAndRestart() {
  hop::Hop node;
  assert(node.begin());
  constexpr uint64_t epoch = 1700001000000ULL;
  constexpr uint32_t before_rollover = 0xfffffff0U;
  assert(node.synchronizeClock(epoch, before_rollover) == hop::ClockStatus::Ready);
  assert(node.tick(0x10U) == hop::ClockStatus::Ready);
  assert(last_tick_ms == epoch + 32);

  const int ticks_before_restart = tick_calls;
  const int prekeys_before_restart = prekey_calls;
  assert(node.begin());
  assert(!node.ready());
  assert(node.clockStatus() == hop::ClockStatus::WaitingForSync);
  assert(node.tick(0x20U) == hop::ClockStatus::WaitingForSync);
  assert(tick_calls == ticks_before_restart);
  assert(prekey_calls == prekeys_before_restart);

  uint8_t address[hop::kIdSize] = {};
  assert(node.sendMessage(address, "text/plain", nullptr, 0).status ==
         hop::OperationStatus::ClockNotReady);
}

void testFixedWidthGuardsAndSymbolRouting() {
  constexpr size_t invalid_sizes[] = {0, 1, 31, 33};
  uint8_t bytes[33] = {};
  uint8_t fixed[hop::kIdSize] = {};

  const int abi_before_invalid_secret = abi_calls;
  const int with_secret_before = with_secret_calls;
  for (size_t size : invalid_sizes) {
    hop::Hop restored;
    assert(!restored.begin(bytes, size));
  }
  assert(abi_calls == abi_before_invalid_secret);
  assert(with_secret_calls == with_secret_before);

  hop::Hop restored;
  assert(restored.begin(bytes, hop::kIdSize));
  assert(with_secret_calls == with_secret_before + 1);

  hop::Hop node;
  assert(node.begin());
  assert(node.synchronizeClock(1700002000000ULL, 100) == hop::ClockStatus::Ready);

  const int message_before = message_send_calls;
  const int request_before = service_request_send_calls;
  const int response_before = service_response_send_calls;
  const int address_before = address_calls;
  const int secret_before = secret_calls;

  for (size_t size : invalid_sizes) {
    assert(node.sendMessage(bytes, size, "text/plain", nullptr, 0).status ==
           hop::OperationStatus::InvalidArgument);
    assert(node.sendServiceRequest(bytes, size, "svc", "get", nullptr, 0).status ==
           hop::OperationStatus::InvalidArgument);
    assert(node.sendServiceResponse(bytes, size, bytes, hop::kIdSize, 200, nullptr, 0) ==
           hop::OperationStatus::InvalidArgument);
    assert(node.sendServiceResponse(bytes, hop::kIdSize, bytes, size, 200, nullptr, 0) ==
           hop::OperationStatus::InvalidArgument);
    assert(!node.addressBytes(bytes, size));
    assert(node.secret(bytes, size) == 0);
  }
  assert(message_send_calls == message_before);
  assert(service_request_send_calls == request_before);
  assert(service_response_send_calls == response_before);
  assert(address_calls == address_before);
  assert(secret_calls == secret_before);

  mock_secured = true;
  hop::SendResult message = node.sendMessage(bytes, hop::kIdSize, "text/plain", nullptr, 0, true);
  assert(message.status == hop::OperationStatus::Ok);
  assert(allBytes(message.id, 0xa1));
  assert(message_send_calls == message_before + 1);
  assert(secured_calls > 0);
  assert(service_request_send_calls == request_before);
  assert(allBytes(last_message_dst, 0));

  mock_secured = false;
  hop::SendResult deferred = node.sendMessage(fixed, "text/plain", nullptr, 0);
  assert(deferred.status == hop::OperationStatus::Deferred);
  assert(deferred.accepted());
  assert(service_request_send_calls == request_before);

  hop::SendResult base58_message = node.sendMessage("valid", "hello");
  assert(base58_message.status == hop::OperationStatus::Deferred);
  assert(service_request_send_calls == request_before);
  assert(node.sendMessage("invalid", "hello").status == hop::OperationStatus::InvalidArgument);

  hop::SendResult request = node.sendServiceRequest(fixed, "svc", "get", nullptr, 0);
  assert(request.status == hop::OperationStatus::Ok);
  assert(allBytes(request.id, 0xb2));
  assert(service_request_send_calls == request_before + 1);

  assert(node.sendServiceResponse(fixed, fixed, 204, nullptr, 0) == hop::OperationStatus::Ok);
  assert(service_response_send_calls == response_before + 1);
  assert(node.addressBytes(bytes, hop::kIdSize));
  assert(node.secret(bytes, hop::kIdSize) == hop::kIdSize);
  assert(address_calls == address_before + 1);
  assert(secret_calls == secret_before + 1);
}

void testRpcCorrelationAndCallbackCopies() {
  hop::Hop node;
  assert(node.begin());
  assert(node.synchronizeClock(1700003000000ULL, 1000) == hop::ClockStatus::Ready);

  hop::Message saved_message = {};
  hop::ServiceRequest saved_request = {};
  hop::ServiceResponse saved_response = {};
  int message_callbacks = 0;
  int request_callbacks = 0;
  int response_callbacks = 0;
  uint8_t service_address[hop::kIdSize] = {};
  hop::SendResult outbound_request =
      node.sendServiceRequest(service_address, "weather", "report", nullptr, 0);
  assert(outbound_request.status == hop::OperationStatus::Ok);
  emitted_response_correlation = outbound_request.id;

  node.onMessage([&saved_message, &message_callbacks](const hop::Message &message) {
    saved_message = message;
    ++message_callbacks;
    return true;
  });
  node.onServiceRequest(
      [&saved_request, &request_callbacks](const hop::ServiceRequest &request) -> bool {
        saved_request = request;
        ++request_callbacks;
        return true;
      });
  node.onServiceResponse(
      [&saved_response, &response_callbacks](const hop::ServiceResponse &response) {
        saved_response = response;
        ++response_callbacks;
        return true;
      });

  emit_message = true;
  emit_service_request = true;
  emit_service_response = true;
  assert(node.tick(1100) == hop::ClockStatus::Ready);
  assert(message_callbacks == 1);
  assert(request_callbacks == 1);
  assert(response_callbacks == 1);
  assert(message_was_accepted);

  assert(allBytes(saved_message.id, 0x11));
  assert(allBytes(saved_message.from, 0x22));
  assert(saved_message.contentType == "text/plain");
  assert(bodyEquals(saved_message.body, "hello"));
  assert(saved_message.hops == 7);
  assert(saved_message.createdAtMs == 1700000000123ULL);

  assert(allBytes(saved_request.from, 0x33));
  assert(allBytes(saved_request.requestId, 0x44));
  assert(saved_request.service == "weather");
  assert(saved_request.method == "report");
  assert(bodyEquals(saved_request.body, "72F"));

  assert(allBytes(saved_response.from, 0x55));
  assert(saved_response.correlationId == outbound_request.id);
  assert(saved_response.status == 202);
  assert(bodyEquals(saved_response.body, "stored"));

  const int responses_before = service_response_send_calls;
  assert(node.sendServiceResponse(saved_request, 201, std::string("copied")) ==
         hop::OperationStatus::Ok);
  assert(service_response_send_calls == responses_before + 1);
  assert(allBytes(last_response_to, 0x33));
  assert(allBytes(last_response_request_id, 0x44));
  assert(last_response_status == 201);
  assert(bodyEquals(last_response_body, "copied"));
}

// PLAT-003: HOP_EMBEDDED_ABI_VERSION was bumped to 5 for the §19 relay-pool
// calls and this wrapper bound none of them, so firmware built on it could not
// fail over off a dead relay. Drives all four through the wrapper: the
// pre-begin() guards, the string out-parameter, the nullable available
// out-parameter, and the failover itself, on ONE node that is never restarted.
void testRelayPoolSurface() {
  relay_pool.clear();

  hop::Hop before_begin;
  // Before begin() there is no node, so every call is a safe no-op rather than
  // a null dereference.
  assert(!before_begin.relayAdd("wss://relay-a.example/_hop"));
  assert(before_begin.relayNext().empty());
  before_begin.relayReport("wss://relay-a.example/_hop", false);
  size_t available = 7;
  assert(before_begin.relayPoolSize(&available) == 0);
  assert(available == 0);

  hop::Hop node;
  assert(node.begin());
  assert(node.relayNext().empty());
  assert(node.relayPoolSize() == 0);

  const std::string a = "wss://relay-a.example/_hop";
  const std::string b = "wss://relay-b.example/_hop";
  const int adds_before = relay_add_calls;
  assert(node.relayAdd(a.c_str()));
  assert(node.relayAdd(b.c_str(), false));
  assert(relay_add_calls == adds_before + 2);
  assert(!node.relayAdd(nullptr)); // a null URL never reaches libhop
  assert(relay_add_calls == adds_before + 2);

  available = 0;
  assert(node.relayPoolSize(&available) == 2);
  assert(available == 2);
  assert(node.relayNext() == a);

  // A working relay is kept: no needless churn between two healthy candidates.
  node.relayReport(a.c_str(), true);
  assert(last_relay_report_ok);
  assert(node.relayNext() == a);

  // It goes dark. The same live node must hand back the other candidate, with
  // no restart.
  node.relayReport(a.c_str(), false);
  assert(!last_relay_report_ok);
  assert(node.relayNext() == b);

  // Everything down is WAIT, not offline: nothing to dial, but the pool still
  // knows where to retry.
  node.relayReport(b.c_str(), false);
  assert(node.relayNext().empty());
  available = 99;
  assert(node.relayPoolSize(&available) == 2);
  assert(available == 0);

  assert(relay_next_calls > 0);
  assert(relay_report_calls > 0);
  assert(relay_pool_size_calls > 0);
  relay_pool.clear();
}

void testHostileReproAbi007ThrowingCallback() {
  hop::Hop node;
  assert(node.begin());
  assert(node.synchronizeClock(1700003000000ULL, 1000) == hop::ClockStatus::Ready);
  node.onMessage([](const hop::Message &) -> bool {
    throw std::runtime_error("application callback failure");
  });
  emit_message = true;
  try {
    node.tick(1100);
    assert(!message_was_accepted);
  } catch (const std::exception &) {
    fprintf(stderr, "audit 007 PRE-FIX FAILURE: exception escaped C trampoline "
                    "across extern C boundary\n");
    assert(false && "audit 007: exception escaped C trampoline across extern C boundary");
  }
}

void testHostileReproAbi006ReentrantFreeInCallback() {
  hop::Hop node;
  assert(node.begin());
  assert(node.synchronizeClock(1700003000000ULL, 1000) == hop::ClockStatus::Ready);
  int free_calls_during_callback = 0;
  bool reentrant_begin_rejected = false;
  node.onMessage([&node, &free_calls_during_callback, &reentrant_begin_rejected](const hop::Message &) -> bool {
    int before = free_calls;
    reentrant_begin_rejected = !node.begin();
    free_calls_during_callback = free_calls - before;
    return true;
  });
  emit_message = true;
  assert(node.tick(1100) == hop::ClockStatus::Ready);
  assert(reentrant_begin_rejected && "begin during active callback must be rejected");
  assert(free_calls_during_callback == 0 && "node must not be freed reentrantly during active callback");
}

// A ready node with a clean fake queue, ticked at chosen monotonic times.
void readyNode(hop::Hop &node) {
  queued_requests.clear();
  queued_responses.clear();
  sent_replies.clear();
  assert(node.begin());
  assert(node.synchronizeClock(1700004000000ULL, 0) == hop::ClockStatus::Ready);
}

typedef std::pair<uint16_t, std::string> Sent;

void testHandlerReturnValueIsTheReply() {
  hop::Hop node;
  readyNode(node);
  node.on("text",
          [](const hop::ServiceRequest &r) { return "got " + r.text(); });
  node.on("conflict",
          [](const hop::ServiceRequest &) { return hop::Reply(409, "no"); });
  node.on("empty", [](const hop::ServiceRequest &) { return hop::Reply(); });
  queued_requests = {{1, "text", "a"}, {2, "conflict", ""}, {3, "empty", ""}};
  node.tick(10);
  node.tick(20);
  assert((sent_replies == std::vector<Sent>{Sent(200, "got a"), Sent(409, "no"),
                                            Sent(204, "")}));
  assert(queued_requests.empty());
}

void testSlowHandlerRunsOnce() {
  hop::Hop node;
  readyNode(node);
  int runs = 0;
  // A handler that pumps the radio while it works is not handed its request
  // again.
  node.on("slow", [&node, &runs](const hop::ServiceRequest &) {
    ++runs;
    node.tick(600);
    node.tick(5000);
    return "done";
  });
  queued_requests = {{1, "slow", ""}};
  node.tick(10);
  node.tick(5010);
  assert(runs == 1);
  assert((sent_replies == std::vector<Sent>{Sent(200, "done")}));
}

void testThrowingHandlerGetsThreeAttemptsThenFails() {
  hop::Hop node;
  readyNode(node);
  int runs = 0;
  std::vector<std::string> reported;
  node.onHandlerError(
      [&reported](const std::array<uint8_t, hop::kIdSize> &, const char *what) {
        reported.push_back(what);
      });
  node.on("broken", [&runs](const hop::ServiceRequest &) -> hop::Reply {
    ++runs;
    throw std::runtime_error("secret detail");
  });
  queued_requests = {{1, "broken", ""}};
  node.tick(10);
  assert(runs == 1);
  node.tick(20);
  assert(runs == 2);
  node.tick(30);
  node.tick(1019);
  assert(runs == 2);
  assert(sent_replies.empty());
  node.tick(1020);
  assert(runs == 3);
  assert((sent_replies == std::vector<Sent>{Sent(500, "the handler failed")}));
  node.tick(3000);
  assert(runs == 3);
  assert(reported.size() == 3 && reported[0] == "secret detail");

  // onServiceRequest() keeps "throw means redeliver", with the same bound.
  hop::Hop catch_all;
  readyNode(catch_all);
  int calls = 0;
  catch_all.onServiceRequest([&calls](const hop::ServiceRequest &) -> bool {
    ++calls;
    throw std::runtime_error("boom");
  });
  queued_requests = {{1, "any", ""}};
  for (uint32_t now = 10; now < 3000; now += 10) {
    catch_all.tick(now);
  }
  assert(calls == 3);
  assert((sent_replies == std::vector<Sent>{Sent(500, "the handler failed")}));
}

void testUnknownServiceGets404AfterTwoSeconds() {
  hop::Hop node;
  readyNode(node);
  node.on("known", [](const hop::ServiceRequest &) { return "ok"; });
  queued_requests = {{1, "missing", ""}};
  node.tick(10);
  node.tick(2009);
  assert(sent_replies.empty());
  node.tick(2010);
  assert((sent_replies == std::vector<Sent>{Sent(404, "no such service")}));
  assert(queued_requests.empty());

  // A handler registered inside the window answers instead.
  sent_replies.clear();
  queued_requests = {{2, "late", ""}};
  node.tick(3000);
  node.on("late", [](const hop::ServiceRequest &) { return "here"; });
  node.tick(3500);
  node.tick(9000);
  assert((sent_replies == std::vector<Sent>{Sent(200, "here")}));

  // With no on() handler at all, nothing is polled or answered.
  hop::Hop bare;
  readyNode(bare);
  queued_requests = {{3, "missing", ""}};
  bare.tick(10);
  bare.tick(9000);
  assert(sent_replies.empty() && queued_requests.size() == 1);
}

void testRefusedReplyDoesNotRunTheHandlerAgain() {
  hop::Hop node;
  readyNode(node);
  int runs = 0;
  int reported = 0;
  node.onHandlerError([&reported](const std::array<uint8_t, hop::kIdSize> &,
                                  const char *) { ++reported; });
  node.on("big", [&runs](const hop::ServiceRequest &) {
    ++runs;
    return std::string(max_reply_bytes + 1, 'x');
  });
  queued_requests = {{1, "big", ""}};
  node.tick(10);
  node.tick(2000);
  assert(runs == 1 && reported == 1);
  assert((sent_replies == std::vector<Sent>{Sent(500, "the handler failed")}));
}

void testFirstReplyWins() {
  hop::Hop node;
  readyNode(node);
  node.on("manual", [&node](const hop::ServiceRequest &r) {
    assert(node.sendServiceResponse(r, 202, "first") ==
           hop::OperationStatus::Ok);
    return "second";
  });
  queued_requests = {{1, "manual", ""}};
  node.tick(10);
  node.tick(20);
  assert((sent_replies == std::vector<Sent>{Sent(202, "first")}));
}

void testRequestCallsBackOnceAndLeavesUnknownRepliesQueued() {
  hop::Hop node;
  readyNode(node);
  learned_codes.clear();
  std::vector<std::string> answers;
  const hop::ReplyHandler keep = [&answers](const hop::ServiceResponse &r) {
    answers.push_back(std::to_string(r.status) + " " + r.text());
  };

  next_request_id = 0x21;
  const hop::SendResult sent =
      node.request("hop2:desk", "parts/orders", "reserve", "{}", keep);
  assert(sent.status == hop::OperationStatus::Ok && allBytes(sent.id, 0x21));
  assert((learned_codes == std::vector<std::string>{"hop2:desk"}));
  next_request_id = 0x22;
  assert(node.request("base58address", "parts/orders", "reserve", "{}", keep)
             .status == hop::OperationStatus::Ok);
  next_request_id = 0xb2;

  // Refused at once, sent nowhere, and never called back.
  const int sends_before = service_request_send_calls;
  assert(node.request("bad:code", "s", "m", "", keep).status ==
         hop::OperationStatus::InvalidArgument);
  assert(node.request("invalid", "s", "m", "", keep).status ==
         hop::OperationStatus::InvalidArgument);
  assert(node.request("hop2:desk", "s", "m", "", hop::ReplyHandler()).status ==
         hop::OperationStatus::InvalidArgument);
  hop::Hop closed;
  assert(closed.request("hop2:desk", "s", "m", "", keep).status ==
         hop::OperationStatus::NotInitialized);
  assert(service_request_send_calls == sends_before);

  // 0x77 is not ours; 0x22 answers before 0x21, with an error status.
  queued_responses = {{0x77, 200, "stranger"}, {0x22, 409, "no"}};
  node.tick(10);
  queued_responses.push_back({0x21, 201, "yes"});
  node.tick(20);
  node.tick(30);
  assert((answers == std::vector<std::string>{"409 no", "201 yes"}));
  assert(queued_responses.size() == 1 && queued_responses[0].id == 0x77);

  // Code that polls by hand still sees what request() did not claim.
  int by_hand = 0;
  node.onServiceResponse([&by_hand](const hop::ServiceResponse &r) {
    assert(r.text() == "stranger");
    ++by_hand;
    return true;
  });
  node.tick(40);
  assert(by_hand == 1 && queued_responses.empty());
}

void testReplyToAMessageGoesToItsSender() {
  hop::Hop node;
  readyNode(node);
  hop::Message message = {};
  message.from.fill(0x22);
  assert(node.reply(message, "pong").accepted());
  assert(allBytes(last_message_dst, 0x22));
}

} // namespace

int main() {
  testClockGateAndRecovery();
  testMonotonicRolloverAndRestart();
  testFixedWidthGuardsAndSymbolRouting();
  testRpcCorrelationAndCallbackCopies();
  testRelayPoolSurface();
  testHostileReproAbi007ThrowingCallback();
  testHostileReproAbi006ReentrantFreeInCallback();
  testHandlerReturnValueIsTheReply();
  testSlowHandlerRunsOnce();
  testThrowingHandlerGetsThreeAttemptsThenFails();
  testUnknownServiceGets404AfterTwoSeconds();
  testRefusedReplyDoesNotRunTheHandlerAgain();
  testFirstReplyWins();
  testRequestCallsBackOnceAndLeavesUnknownRepliesQueued();
  testReplyToAMessageGoesToItsSender();
  assert(new_calls > 0);
  assert(free_calls > 0);
  assert(inbox_poll_calls > 0);
  assert(service_request_poll_calls > 0);
  assert(service_response_poll_calls > 0);
  return 0;
}
