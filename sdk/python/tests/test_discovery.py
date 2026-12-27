"""Proofs for reachable-by-name: the reach record, and the full HTTPS well-known + WSS discovery
round trip against a real self-signed HTTPS server (the cert is generated in-process by
hop_endpoint.dev_tls, no openssl CLI; needs the dev dependency `cryptography`)."""
import time
import unittest
from unittest.mock import MagicMock, patch

from hop_endpoint import HopEndpoint
from hop_endpoint import _ffi as ffi


class ReachRecord(unittest.TestCase):
    def test_sign_verify_and_tamper(self):
        e = HopEndpoint()
        try:
            rec = e.sign_reach("wss://myaddress.com/_hop", 3600)
            info = ffi.verify_reach(rec, int(time.time()))
            self.assertIsNotNone(info)
            self.assertEqual(info["endpoint"], "wss://myaddress.com/_hop")
            self.assertEqual(info["address_b58"], ffi.to_b58(e.legacy_address_bytes))
            bad = bytearray(rec)
            bad[-1] ^= 0xFF
            self.assertIsNone(ffi.verify_reach(bytes(bad), int(time.time())))
        finally:
            e.close()


class Discovery(unittest.TestCase):
    def test_tls_discovery_yields_contact_code_only_with_certificate_validation(self):
        from hop_endpoint.discovery import resolve, well_known_body

        server = HopEndpoint()
        try:
            body = well_known_body(server, "wss://example.test/_hop").encode()
            response = MagicMock(status=200)
            response.read.return_value = body
            conn = MagicMock()
            conn.getresponse.return_value = response
            with patch("hop_endpoint.discovery.http.client.HTTPSConnection", return_value=conn):
                secure = resolve("https://example.test")
                insecure = resolve("https://example.test", insecure_tls=True)
            self.assertEqual(secure["contact_code"], server.contact_code)
            self.assertIsNone(insecure["contact_code"])
            self.assertEqual(secure["address_bytes"], server.legacy_address_bytes)
            with self.assertRaises(ValueError):
                resolve("http://example.test")
        finally:
            server.close()

    def test_dial_by_name_round_trip(self):
        from hop_endpoint.dev_tls import server_context

        port = 8446
        public_url = f"wss://localhost:{port}/_hop"
        ctx = server_context()  # in-process self-signed cert, no openssl CLI

        server = HopEndpoint()
        server.on("acme/orders", lambda req, reply: reply(201, req.args))
        server.attach("127.0.0.1", port, ctx, public_url)  # WSS + well-known in one call

        client = HopEndpoint()
        try:
            address = client.dial_by_name(f"https://localhost:{port}", insecure_tls=True)
            self.assertEqual(address, ffi.to_b58(server.legacy_address_bytes))
            status, body = client.request(address, "acme/orders", "create", b"widget")
            self.assertEqual(status, 201)
            self.assertEqual(body, b"widget")
        finally:
            server.close()
            client.close()


if __name__ == "__main__":
    unittest.main()
