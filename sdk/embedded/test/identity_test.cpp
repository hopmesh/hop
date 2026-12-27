#include "Hop.h"
#include <cassert>
#include <cstring>

int main() {
  hop::Hop alice;
  hop::Hop bob;
  assert(alice.begin() && bob.begin());
  uint8_t address[32], expected[32], routing[32], legacy[32];
  const auto code = alice.contactCode();
  assert(!code.empty());
  assert(alice.addressBytes(expected, sizeof(expected)));
  assert(bob.synchronizeClock(1700000000000ULL, 0) == hop::ClockStatus::Ready);
  assert(bob.sendMessage(expected, sizeof(expected), "text/plain", nullptr, 0)
             .status == hop::OperationStatus::UnknownIdentity);
  assert(bob.learnContactCode(code.c_str(), address, sizeof(address)));
  assert(alice.addressBytes(expected, sizeof(expected)));
  assert(std::memcmp(address, expected, sizeof(address)) == 0);
  assert(
      bob.resolveAddress(address, sizeof(address), routing, sizeof(routing)));
  assert(alice.legacyAddress(legacy, sizeof(legacy)));
  assert(std::memcmp(routing, legacy, sizeof(routing)) == 0);
  bool seen = false;
  assert(bob.pollIdentityEvents([&](const hop::IdentityEvent &event) {
    assert(event.kind == "moved");
    assert(event.newAddress.size() == 32);
    assert(std::memcmp(event.newAddress.data(), address, 32) == 0);
    assert(bob.acceptIdentityEvent(event.id.data(), event.id.size()));
    seen = true;
  }));
  assert(seen);
}
