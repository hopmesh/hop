import unittest

from hop_endpoint import _ffi


class IdentityTests(unittest.TestCase):
    def test_contact_code_and_identity_event(self):
        alice = _ffi.node_new()
        bob = _ffi.node_new()
        try:
            address = _ffi.learn_contact_code(bob, _ffi.contact_code(alice))
            self.assertEqual(address, _ffi.address(alice))
            self.assertEqual(_ffi.resolve_address(bob, address), _ffi.legacy_address(alice))
            events = _ffi.poll_identity_events(bob)
            self.assertEqual(len(events), 1)
            self.assertEqual(events[0]["kind"], "moved")
            self.assertEqual(events[0]["new_address"], address)
            self.assertTrue(_ffi.accept_identity_event(bob, events[0]["id"]))
            self.assertEqual(_ffi.poll_identity_events(bob), [])
        finally:
            _ffi.node_free(alice)
            _ffi.node_free(bob)
