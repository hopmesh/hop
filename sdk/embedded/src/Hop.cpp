// Implementation of the Hop for Embedded wrapper. The libhop functions it calls
// are declared in the extern "C" block below, exactly as they appear in the C
// ABI header (hop.h). The wrapper does not #include hop.h so it builds before
// the release step stages the header; it links against the prebuilt libhop.a
// for the target chip. Keep these signatures in step with hop.h.

#include "Hop.h"

#include <algorithm>

extern "C" {

// Version + lifecycle.
uint32_t hop_abi_version(void);
const HopNode *hop_node_new(void);
const HopNode *hop_node_with_secret(const uint8_t *secret,
                                    uintptr_t secret_len);
void hop_node_free(const HopNode *node);

// Identity + presence.
bool hop_node_address(const HopNode *node, uint8_t *out);
bool hop_node_legacy_address(const HopNode *node, uint8_t *out);
bool hop_node_resolve_address(const HopNode *node, const uint8_t *address,
                              uint8_t *out);
uintptr_t hop_node_contact_code(const HopNode *node, char *out,
                                uintptr_t capacity);
bool hop_learn_contact_code(const HopNode *node, const char *code,
                            uint8_t *out);
bool hop_poll_identity_events(const HopNode *node,
                              void (*sink)(void *, const uint8_t *,
                                           const char *, const uint8_t *,
                                           const uint8_t *, const uint8_t *,
                                           const uint8_t *, const uint8_t *,
                                           const uint8_t *),
                              void *ctx);
bool hop_accept_identity_event(const HopNode *node, const uint8_t *id);
uintptr_t hop_node_secret(const HopNode *node, uint8_t *out);
void hop_node_set_name(const HopNode *node, const char *name);

// Time + prekey.
void hop_node_tick(const HopNode *node, uint64_t now_ms);
bool hop_publish_prekey(const HopNode *node);

// Forward-secret messaging.
bool hop_send_message(const HopNode *node, const uint8_t *dst,
                      const char *content_type, const uint8_t *body,
                      uintptr_t body_len, bool request_ack, uint8_t *out_id);
bool hop_is_secured(const HopNode *node, const uint8_t *addr);
void hop_poll_inbox(const HopNode *node,
                    bool (*sink)(void *ctx, const uint8_t *inbox_id,
                                 const uint8_t *from, const char *content_type,
                                 const uint8_t *body, uintptr_t body_len,
                                 uint8_t hops, uint64_t created_at_ms),
                    void *ctx);

// Directory + addressed service RPC.
void hop_subscribe(const HopNode *node, const char *topic);
bool hop_send_service_request(const HopNode *node, const uint8_t *dst,
                              const char *service, const char *method,
                              const uint8_t *args, uintptr_t args_len,
                              uint8_t *out_id);
bool hop_send_service_response(const HopNode *node, const uint8_t *to,
                               const uint8_t *for_request_id, uint16_t status,
                               const uint8_t *body, uintptr_t body_len);
bool hop_accept_service_response(const HopNode *node,
                                 const uint8_t *for_request_id);
bool hop_accept_service_request(const HopNode *node, const uint8_t *request_id);
bool hop_reject_service_request(const HopNode *node, const uint8_t *request_id);
bool hop_node_is_encrypted(const HopNode *node);
void hop_poll_service_requests(
    const HopNode *node,
    bool (*sink)(void *ctx, const uint8_t *from, const uint8_t *request_id,
                 const char *service, const char *method, const uint8_t *args,
                 uintptr_t args_len),
    void *ctx);
void hop_poll_service_responses(
    const HopNode *node,
    bool (*sink)(void *ctx, const uint8_t *from, const uint8_t *for_request_id,
                 uint16_t status, const uint8_t *body, uintptr_t body_len),
    void *ctx);
// Bearer seam.
void hop_link_up(const HopNode *node, uint64_t link, uint32_t role);
void hop_bytes_received(const HopNode *node, uint64_t link, const uint8_t *data,
                        uintptr_t len);
void hop_link_down(const HopNode *node, uint64_t link);
void hop_drain_outgoing(const HopNode *node,
                        void (*sink)(void *ctx, uint64_t link,
                                     const uint8_t *bytes, uintptr_t len),
                        void *ctx);

// Address encoding.
uintptr_t hop_address_to_base58(const uint8_t *addr, char *out,
                                uintptr_t out_cap);
bool hop_address_from_base58(const char *text, uint8_t *out32);

// §19 relay pool.
bool hop_relay_add(const HopNode *node, const char *url, bool configured);
uintptr_t hop_relay_next(const HopNode *node, char *out, uintptr_t out_cap);
void hop_relay_report(const HopNode *node, const char *url, bool ok);
uintptr_t hop_relay_pool_size(const HopNode *node, uintptr_t *out_available);

// §32 hps:// pub/sub: services and channels, the surface the v5 -> v6 ABI bump
// added because the C ABI exported none of it, so nothing sitting on this ABI
// could reach a channel at all. These are declared, not yet wrapped: this
// extern "C" block is the wrapper's whole FFI layer, so declaring them here is
// what makes a firmware build link against a libhop that actually exports them.
// There is deliberately no C++ surface over them yet, and this comment is the
// honest record of that: read nothing below as a capability a sketch can
// already call.
//
// A publication is NOT one-to-one fan-out and NOT a multicast bundle. It is a
// single body encrypted once to the topic's content key, signed per writer, and
// flooded once. Membership, invites and revocation are all properties of that
// key handoff rather than of any per-recipient send, which is why hop_hps_reach
// is the only delivery number a UI can honestly show: a flood has no
// per-recipient receipt to count.
//
// kind/access/visibility cross as plain uint32_t (HopHpsKind, HopHpsAccess and
// HopHpsVisibility in hop.h). An out-of-range discriminant makes the call FAIL,
// and is never defaulted on either side of the boundary, because reading a
// garbage int as Open would hand a topic's keys to anyone who asks.

// The bool, not out_pubkey_len, is what says registration happened: a channel's
// writers sign with their own identity, so it has no service key and succeeds
// having written zero bytes. Collapsing the two would report every successful
// channel as a failure.
bool hop_hps_register(const HopNode *node, const char *path, uint32_t kind,
                      uint32_t access, uint32_t visibility, uint8_t *out_pubkey,
                      uintptr_t out_pubkey_cap, uintptr_t *out_pubkey_len);
bool hop_hps_subscribe(const HopNode *node, const uint8_t *host,
                       const char *path, uint8_t *out_id);
bool hop_hps_publish(const HopNode *node, const char *path, const uint8_t *body,
                     uintptr_t body_len, uint8_t *out_id);
// Accept-to-remove, exactly like hop_poll_inbox: returning true from the sink
// accepts the publication and core drops it, false leaves the row queued for
// redelivery.
void hop_poll_hps_messages(const HopNode *node,
                           bool (*sink)(void *ctx, const uint8_t *id,
                                        const char *path, const uint8_t *sender,
                                        const uint8_t *body,
                                        uintptr_t body_len),
                           void *ctx);
bool hop_accept_hps_message(const HopNode *node, const uint8_t *id);
bool hop_hps_invite(const HopNode *node, const char *path, const uint8_t *dest,
                    uint8_t *out_id);
bool hop_hps_accept_invite(const HopNode *node, const uint8_t *host,
                           const char *path, uint8_t *out_id);
bool hop_hps_decline_invite(const HopNode *node, const uint8_t *host,
                            const char *path);
// Take-and-clear, NOT accept-to-remove: a drained invite is gone from storage,
// so a host must persist what it surfaces or the invite is lost.
void hop_poll_hps_invites(const HopNode *node,
                          void (*sink)(void *ctx, const uint8_t *host,
                                       const char *path, uint32_t kind),
                          void *ctx);
// out_has_id is why the bool alone is not enough: leaving a topic this node
// HOSTS sends no bundle, which is a success with no id rather than a failure.
bool hop_hps_leave(const HopNode *node, const char *path, uint8_t *out_id,
                   bool *out_has_id);
uintptr_t hop_hps_pending(const HopNode *node, const char *path,
                          void (*sink)(void *ctx, const uint8_t *addr),
                          void *ctx);
bool hop_hps_approve(const HopNode *node, const char *path,
                     const uint8_t *requester, uint8_t *out_id);
bool hop_hps_deny(const HopNode *node, const char *path,
                  const uint8_t *requester);
// Selective forward rotation, which is how a member is REVOKED. remove_count is
// a COUNT of 32-byte addresses packed back to back, so the call reads
// remove_count * 32 bytes: passing a byte length here would read 32 times past
// the array.
intptr_t hop_hps_rekey(const HopNode *node, const char *path,
                       const char *new_path, const uint8_t *remove,
                       uintptr_t remove_count,
                       void (*sink)(void *ctx, const uint8_t *id), void *ctx);
uint32_t hop_hps_reach(const HopNode *node, const char *path);
uintptr_t hop_hps_members(const HopNode *node, const char *path,
                          void (*sink)(void *ctx, const uint8_t *addr),
                          void *ctx);
uintptr_t hop_hps_my_topics(const HopNode *node,
                            void (*sink)(void *ctx, const uint8_t *host,
                                         const char *path, uint32_t kind,
                                         bool hosting, uint32_t access),
                            void *ctx);
uintptr_t hop_hps_browse(const HopNode *node,
                         void (*sink)(void *ctx, const uint8_t *host,
                                      const char *path, uint32_t kind,
                                      const char *title, const char *summary,
                                      uint32_t access),
                         void *ctx);

} // extern "C"

namespace hop {

namespace {

constexpr uint64_t kProviderLagToleranceMs = 1000;

std::array<uint8_t, kIdSize> copyId(const uint8_t *bytes) {
  std::array<uint8_t, kIdSize> result = {};
  if (bytes != nullptr) {
    std::copy(bytes, bytes + kIdSize, result.begin());
  }
  return result;
}

std::vector<uint8_t> copyBytes(const uint8_t *bytes, size_t len) {
  if (bytes == nullptr || len == 0) {
    return std::vector<uint8_t>();
  }
  return std::vector<uint8_t>(bytes, bytes + len);
}
} // namespace

class CallbackGuard {
public:
  CallbackGuard(int &depth, bool &deferred_reset, Hop *hop)
      : depth_(depth), deferred_reset_(deferred_reset), hop_(hop) {
    ++depth_;
  }
  ~CallbackGuard() {
    --depth_;
    if (depth_ == 0 && deferred_reset_) {
      deferred_reset_ = false;
      if (hop_) {
        hop_->resetNode();
      }
    }
  }

private:
  int &depth_;
  bool &deferred_reset_;
  Hop *hop_;
};

Hop::~Hop() { resetNode(); }

bool Hop::begin() {
  if (in_callback_ > 0) {
    return false;
  }
  resetNode();
  resetClock();
  if (hop_abi_version() != HOP_EMBEDDED_ABI_VERSION) {
    return false;
  }
  node_ = hop_node_new();
  clock_status_ = node_ == nullptr ? ClockStatus::NotInitialized
                                   : ClockStatus::WaitingForSync;
  return node_ != nullptr;
}

bool Hop::begin(const uint8_t *secret, size_t secret_len) {
  if (in_callback_ > 0) {
    return false;
  }
  if (secret == nullptr || secret_len != kIdSize) {
    return false;
  }
  resetNode();
  resetClock();
  if (hop_abi_version() != HOP_EMBEDDED_ABI_VERSION) {
    return false;
  }
  node_ = hop_node_with_secret(secret, static_cast<uintptr_t>(secret_len));
  clock_status_ = node_ == nullptr ? ClockStatus::NotInitialized
                                   : ClockStatus::WaitingForSync;
  return node_ != nullptr;
}

ClockStatus Hop::synchronizeClock(uint64_t unix_epoch_ms,
                                  uint32_t monotonic_ms) {
  if (node_ == nullptr) {
    clock_status_ = ClockStatus::NotInitialized;
    return clock_status_;
  }
  return acceptUnixTime(unix_epoch_ms, monotonic_ms, true);
}

ClockStatus Hop::tick(uint32_t monotonic_ms) {
  if (node_ == nullptr) {
    clock_status_ = ClockStatus::NotInitialized;
    return clock_status_;
  }

  uint64_t provided_unix_ms = 0;
  if (unix_time_provider_ && unix_time_provider_(provided_unix_ms)) {
    if (acceptUnixTime(provided_unix_ms, monotonic_ms, true) !=
        ClockStatus::Ready) {
      return clock_status_;
    }
  } else if (clock_status_ == ClockStatus::Implausible ||
             clock_status_ == ClockStatus::Regressed ||
             clock_status_ == ClockStatus::Stale) {
    return clock_status_;
  } else if (!monotonic_anchored_) {
    clock_status_ = ClockStatus::WaitingForSync;
    return clock_status_;
  } else {
    const uint32_t elapsed_ms = monotonic_ms - last_monotonic_ms_;
    if (acceptUnixTime(last_unix_epoch_ms_ + elapsed_ms, monotonic_ms, false) !=
        ClockStatus::Ready) {
      return clock_status_;
    }
  }

  pump();
  return clock_status_;
}

void Hop::subscribe(const char *topic) {
  if (node_ != nullptr) {
    hop_subscribe(node_, topic);
  }
}

SendResult Hop::sendMessage(const uint8_t *dst, size_t dst_len,
                            const char *content_type, const uint8_t *body,
                            size_t body_len, bool request_ack) {
  if (node_ == nullptr) {
    return result(OperationStatus::NotInitialized);
  }
  if (!ready()) {
    return result(OperationStatus::ClockNotReady);
  }
  if (dst == nullptr || dst_len != kIdSize || content_type == nullptr ||
      (body == nullptr && body_len != 0)) {
    return result(OperationStatus::InvalidArgument);
  }

  SendResult send_result = result(OperationStatus::CoreError);
  if (!hop_send_message(node_, dst, content_type, body,
                        static_cast<uintptr_t>(body_len), request_ack,
                        send_result.id.data())) {
    uint8_t routing[kIdSize];
    if (!hop_node_resolve_address(node_, dst, routing))
      send_result.status = OperationStatus::UnknownIdentity;
    return send_result;
  }
  send_result.status = hop_is_secured(node_, dst) ? OperationStatus::Ok
                                                  : OperationStatus::Deferred;
  return send_result;
}

SendResult Hop::sendMessage(const std::string &dst_base58,
                            const std::string &body, bool request_ack,
                            const char *content_type) {
  uint8_t dst[kIdSize];
  if (!hop_address_from_base58(dst_base58.c_str(), dst)) {
    return result(OperationStatus::InvalidArgument);
  }
  return sendMessage(dst, sizeof(dst), content_type,
                     reinterpret_cast<const uint8_t *>(body.data()),
                     body.size(), request_ack);
}

SendResult Hop::sendServiceRequest(const uint8_t *dst, size_t dst_len,
                                   const char *service, const char *method,
                                   const uint8_t *body, size_t body_len) {
  if (node_ == nullptr) {
    return result(OperationStatus::NotInitialized);
  }
  if (!ready()) {
    return result(OperationStatus::ClockNotReady);
  }
  if (dst == nullptr || dst_len != kIdSize || service == nullptr ||
      method == nullptr || (body == nullptr && body_len != 0)) {
    return result(OperationStatus::InvalidArgument);
  }

  SendResult send_result = result(OperationStatus::CoreError);
  if (hop_send_service_request(node_, dst, service, method, body,
                               static_cast<uintptr_t>(body_len),
                               send_result.id.data())) {
    send_result.status = OperationStatus::Ok;
  } else {
    uint8_t routing[kIdSize];
    if (!hop_node_resolve_address(node_, dst, routing))
      send_result.status = OperationStatus::UnknownIdentity;
  }
  return send_result;
}

SendResult Hop::sendServiceRequest(const std::string &dst_base58,
                                   const char *service, const char *method,
                                   const std::string &body) {
  uint8_t dst[kIdSize];
  if (!hop_address_from_base58(dst_base58.c_str(), dst)) {
    return result(OperationStatus::InvalidArgument);
  }
  return sendServiceRequest(dst, sizeof(dst), service, method,
                            reinterpret_cast<const uint8_t *>(body.data()),
                            body.size());
}

OperationStatus Hop::sendServiceResponse(const uint8_t *to, size_t to_len,
                                         const uint8_t *request_id,
                                         size_t request_id_len, uint16_t status,
                                         const uint8_t *body, size_t body_len) {
  if (node_ == nullptr) {
    return OperationStatus::NotInitialized;
  }
  if (!ready()) {
    return OperationStatus::ClockNotReady;
  }
  if (to == nullptr || to_len != kIdSize || request_id == nullptr ||
      request_id_len != kIdSize || (body == nullptr && body_len != 0)) {
    return OperationStatus::InvalidArgument;
  }
  if (hop_send_service_response(node_, to, request_id, status, body,
                                static_cast<uintptr_t>(body_len)))
    return OperationStatus::Ok;
  uint8_t routing[kIdSize];
  return hop_node_resolve_address(node_, to, routing)
             ? OperationStatus::CoreError
             : OperationStatus::UnknownIdentity;
}

OperationStatus Hop::sendServiceResponse(const ServiceRequest &request,
                                         uint16_t status,
                                         const std::string &body) {
  return sendServiceResponse(
      request.from.data(), request.from.size(), request.requestId.data(),
      request.requestId.size(), status,
      reinterpret_cast<const uint8_t *>(body.data()), body.size());
}

bool Hop::acceptServiceResponse(const uint8_t *request_id,
                                size_t request_id_len) {
  if (!ready() || request_id == nullptr || request_id_len != kIdSize) {
    return false;
  }
  return hop_accept_service_response(node_, request_id);
}

bool Hop::acceptServiceRequest(const uint8_t *request_id,
                               size_t request_id_len) {
  if (!ready() || request_id == nullptr || request_id_len != kIdSize) {
    return false;
  }
  return hop_accept_service_request(node_, request_id);
}

bool Hop::rejectServiceRequest(const uint8_t *request_id,
                               size_t request_id_len) {
  if (!ready() || request_id == nullptr || request_id_len != kIdSize) {
    return false;
  }
  return hop_reject_service_request(node_, request_id);
}

bool Hop::isEncrypted() const {
  if (node_ == nullptr) {
    return false;
  }
  return hop_node_is_encrypted(node_);
}

OperationStatus Hop::linkUp(uint64_t link, LinkRole role) {
  if (node_ == nullptr) {
    return OperationStatus::NotInitialized;
  }
  if (!ready()) {
    return OperationStatus::ClockNotReady;
  }
  hop_link_up(node_, link, static_cast<uint32_t>(role));
  return OperationStatus::Ok;
}

OperationStatus Hop::bytesReceived(uint64_t link, const uint8_t *data,
                                   size_t len) {
  if (node_ == nullptr) {
    return OperationStatus::NotInitialized;
  }
  if (!ready()) {
    return OperationStatus::ClockNotReady;
  }
  if (data == nullptr && len != 0) {
    return OperationStatus::InvalidArgument;
  }
  hop_bytes_received(node_, link, data, static_cast<uintptr_t>(len));
  return OperationStatus::Ok;
}

OperationStatus Hop::linkDown(uint64_t link) {
  if (node_ == nullptr) {
    return OperationStatus::NotInitialized;
  }
  hop_link_down(node_, link);
  return OperationStatus::Ok;
}

bool Hop::addressBytes(uint8_t *out, size_t out_len) const {
  if (node_ == nullptr || out == nullptr || out_len != kIdSize) {
    return false;
  }
  return hop_node_address(node_, out);
}

std::string Hop::address() const {
  if (node_ == nullptr) {
    return std::string();
  }
  uint8_t addr[kIdSize];
  if (!hop_node_address(node_, addr)) {
    return std::string();
  }
  char buf[64];
  uintptr_t n = hop_address_to_base58(addr, buf, sizeof(buf));
  return std::string(buf, static_cast<size_t>(n));
}

bool Hop::legacyAddress(uint8_t *out, size_t out_len) const {
  return node_ && out && out_len == kIdSize &&
         hop_node_legacy_address(node_, out);
}

bool Hop::resolveAddress(const uint8_t *address, size_t len, uint8_t *out,
                         size_t out_len) const {
  return node_ && address && len == kIdSize && out && out_len == kIdSize &&
         hop_node_resolve_address(node_, address, out);
}

std::string Hop::contactCode() const {
  if (!node_)
    return {};
  const auto size = hop_node_contact_code(node_, nullptr, 0);
  if (!size)
    return {};
  std::vector<char> out(size);
  if (hop_node_contact_code(node_, out.data(), size) != size)
    return {};
  return std::string(out.data(), size - 1);
}

bool Hop::learnContactCode(const char *code, uint8_t *out, size_t out_len) {
  return node_ && code && out && out_len == kIdSize &&
         hop_learn_contact_code(node_, code, out);
}

bool Hop::pollIdentityEvents(
    const std::function<void(const IdentityEvent &)> &sink) const {
  if (!node_ || !sink)
    return false;
  auto callback = [](void *ctx, const uint8_t *id, const char *kind,
                     const uint8_t *routing, const uint8_t *old,
                     const uint8_t *new_address, const uint8_t *expected,
                     const uint8_t *received, const uint8_t *request_id) {
    auto copy = [](const uint8_t *p) {
      return p ? std::vector<uint8_t>(p, p + kIdSize) : std::vector<uint8_t>();
    };
    IdentityEvent event{
        copy(id),       copy(routing),  copy(old),        copy(new_address),
        copy(expected), copy(received), copy(request_id), kind};
    (*static_cast<const std::function<void(const IdentityEvent &)> *>(ctx))(
        event);
  };
  return hop_poll_identity_events(
      node_, callback, const_cast<void *>(static_cast<const void *>(&sink)));
}

bool Hop::acceptIdentityEvent(const uint8_t *id, size_t len) {
  return node_ && id && len == kIdSize && hop_accept_identity_event(node_, id);
}

size_t Hop::secret(uint8_t *out, size_t out_len) const {
  if (node_ == nullptr || out == nullptr || out_len != kIdSize) {
    return 0;
  }
  return static_cast<size_t>(hop_node_secret(node_, out));
}

void Hop::setName(const char *name) {
  if (node_ != nullptr) {
    hop_node_set_name(node_, name);
  }
}

bool Hop::relayAdd(const char *url, bool configured) {
  if (node_ == nullptr || url == nullptr) {
    return false;
  }
  return hop_relay_add(node_, url, configured);
}

std::string Hop::relayNext() const {
  if (node_ == nullptr) {
    return std::string();
  }
  // 512 bytes is far past any real endpoint URL and the whole buffer lives on
  // the stack, which matters on a chip with tens of KiB of RAM. The C call
  // writes nothing and returns 0 if a URL would not fit, which surfaces here as
  // "nothing to dial".
  char buffer[512] = {};
  uintptr_t written = hop_relay_next(node_, buffer, sizeof(buffer));
  if (written == 0) {
    return std::string();
  }
  return std::string(buffer, static_cast<size_t>(written));
}

void Hop::relayReport(const char *url, bool ok) {
  if (node_ != nullptr && url != nullptr) {
    hop_relay_report(node_, url, ok);
  }
}

size_t Hop::relayPoolSize(size_t *out_available) const {
  if (out_available != nullptr) {
    *out_available = 0;
  }
  if (node_ == nullptr) {
    return 0;
  }
  uintptr_t available = 0;
  uintptr_t total = hop_relay_pool_size(node_, &available);
  if (out_available != nullptr) {
    *out_available = static_cast<size_t>(available);
  }
  return static_cast<size_t>(total);
}

void Hop::outgoingTrampoline(void *ctx, uint64_t link, const uint8_t *bytes,
                             size_t len) {
  Hop *self = static_cast<Hop *>(ctx);
  if (!self || !self->on_outgoing_) {
    return;
  }
  CallbackGuard guard(self->in_callback_, self->deferred_reset_, self);
  try {
    self->on_outgoing_(link, bytes, len);
  } catch (...) {
  }
}

bool Hop::messageTrampoline(void *ctx, const uint8_t *inbox_id,
                            const uint8_t *from, const char *content_type,
                            const uint8_t *body, size_t body_len, uint8_t hops,
                            uint64_t created_at_ms) {
  Hop *self = static_cast<Hop *>(ctx);
  if (!self || !self->on_message_) {
    return false;
  }
  CallbackGuard guard(self->in_callback_, self->deferred_reset_, self);
  try {
    Message message{copyId(inbox_id),
                    copyId(from),
                    content_type == nullptr ? "" : content_type,
                    copyBytes(body, body_len),
                    hops,
                    created_at_ms};
    return self->on_message_(message);
  } catch (...) {
    return false;
  }
}

bool Hop::requestTrampoline(void *ctx, const uint8_t *from,
                            const uint8_t *request_id, const char *service,
                            const char *method, const uint8_t *args,
                            size_t args_len) {
  Hop *self = static_cast<Hop *>(ctx);
  if (!self || !self->on_service_request_) {
    return false;
  }
  CallbackGuard guard(self->in_callback_, self->deferred_reset_, self);
  try {
    ServiceRequest request{
        copyId(from), copyId(request_id), service == nullptr ? "" : service,
        method == nullptr ? "" : method, copyBytes(args, args_len)};
    return self->on_service_request_(request);
  } catch (...) {
    return false;
  }
}

bool Hop::responseTrampoline(void *ctx, const uint8_t *from,
                             const uint8_t *request_id, uint16_t status,
                             const uint8_t *body, size_t body_len) {
  Hop *self = static_cast<Hop *>(ctx);
  if (!self || !self->on_service_response_) {
    return false;
  }
  CallbackGuard guard(self->in_callback_, self->deferred_reset_, self);
  try {
    ServiceResponse response{copyId(from), copyId(request_id), status,
                             copyBytes(body, body_len)};
    return self->on_service_response_(response);
  } catch (...) {
    return false;
  }
}

void Hop::resetNode() {
  if (in_callback_ > 0) {
    deferred_reset_ = true;
    return;
  }
  if (node_ != nullptr) {
    hop_node_free(node_);
    node_ = nullptr;
  }
}

void Hop::resetClock() {
  prekey_published_ = false;
  monotonic_anchored_ = false;
  wall_sample_anchored_ = false;
  last_monotonic_ms_ = 0;
  last_unix_epoch_ms_ = 0;
  last_wall_sample_ms_ = 0;
  clock_status_ = ClockStatus::NotInitialized;
}

ClockStatus Hop::acceptUnixTime(uint64_t unix_epoch_ms, uint32_t monotonic_ms,
                                bool trusted_wall_sample) {
  if (unix_epoch_ms < kMinPlausibleUnixEpochMs ||
      unix_epoch_ms >= kMaxPlausibleUnixEpochMs) {
    clock_status_ = ClockStatus::Implausible;
    return clock_status_;
  }
  if (trusted_wall_sample && wall_sample_anchored_ &&
      unix_epoch_ms < last_wall_sample_ms_) {
    clock_status_ = ClockStatus::Regressed;
    return clock_status_;
  }

  uint64_t protocol_time_ms = unix_epoch_ms;
  if (monotonic_anchored_) {
    const uint32_t elapsed_ms = monotonic_ms - last_monotonic_ms_;
    const uint64_t expected_ms = last_unix_epoch_ms_ + elapsed_ms;
    if (trusted_wall_sample && unix_epoch_ms < expected_ms &&
        expected_ms - unix_epoch_ms > kProviderLagToleranceMs) {
      clock_status_ = ClockStatus::Stale;
      return clock_status_;
    }
    protocol_time_ms = std::max(unix_epoch_ms, expected_ms);
  }
  if (protocol_time_ms >= kMaxPlausibleUnixEpochMs) {
    clock_status_ = ClockStatus::Implausible;
    return clock_status_;
  }
  if (trusted_wall_sample) {
    wall_sample_anchored_ = true;
    last_wall_sample_ms_ = unix_epoch_ms;
  }

  monotonic_anchored_ = true;
  last_monotonic_ms_ = monotonic_ms;
  last_unix_epoch_ms_ = protocol_time_ms;
  clock_status_ = ClockStatus::Ready;
  hop_node_tick(node_, protocol_time_ms);
  if (!prekey_published_) {
    prekey_published_ = hop_publish_prekey(node_);
  }
  return clock_status_;
}

void Hop::pump() {
  hop_drain_outgoing(node_, &Hop::outgoingTrampoline, this);
  if (on_message_) {
    hop_poll_inbox(node_, &Hop::messageTrampoline, this);
  }
  if (on_service_request_) {
    hop_poll_service_requests(node_, &Hop::requestTrampoline, this);
  }
  if (on_service_response_) {
    hop_poll_service_responses(node_, &Hop::responseTrampoline, this);
  }
}

SendResult Hop::result(OperationStatus status) {
  SendResult send_result = {status, {}};
  return send_result;
}

} // namespace hop
