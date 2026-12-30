"""The reply contract: what a handler may return, and what a caller always gets back."""
import asyncio
import threading
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from unittest import mock

from hop_endpoint import HopEndpoint, HopTimeoutError, UnknownIdentity, connect_in_process
from hop_endpoint import _ffi


class Replies(unittest.TestCase):
    def pair(self, **server_kwargs):
        server, client = HopEndpoint(tick_ms=5, **server_kwargs), HopEndpoint(tick_ms=5)
        self.addCleanup(server.close)
        self.addCleanup(client.close)
        connect_in_process(server, client)
        return server, client

    def test_one_argument_handler_returns_the_reply(self):
        server, client = self.pair()
        server.on("text", lambda req: "hi " + req.json()["name"])
        server.on("json", lambda req: {"got": req.text})
        server.on("empty", lambda req: None)

        async def later(req):
            await asyncio.sleep(0)
            return b"awaited"

        server.on("async", later)
        code = server.contact_code

        res = client.request(code, "text", "get", {"name": "ada"})
        self.assertEqual((res.status, res.text), (200, "hi ada"))
        self.assertEqual(client.request(code, "json", "get", "x").json(), {"got": "x"})
        self.assertEqual(tuple(client.request(server.address, "empty", "get")), (204, b""))
        self.assertEqual(tuple(client.request(server.address_bytes, "async", "get")), (200, b"awaited"))

    def test_first_reply_wins(self):
        server, client = self.pair()
        second = []

        def handler(req, reply):
            reply(409, {"error": "taken"})
            try:
                reply(200, "again")
            except RuntimeError as e:
                second.append(str(e))
            return "ignored"

        server.on("svc", handler)
        res = client.request(server.contact_code, "svc", "get")
        self.assertEqual((res.status, res.json()), (409, {"error": "taken"}))
        self.wait_for(lambda: second)
        self.assertEqual(second, ["reply already sent"])

    def test_reply_may_come_later_from_another_thread(self):
        server, client = self.pair()
        runs = []

        def handler(req, reply):
            runs.append(1)
            threading.Timer(0.3, reply, (201, "later")).start()

        server.on("svc", handler)
        self.assertEqual(tuple(client.request(server.contact_code, "svc", "get")), (201, b"later"))
        self.assertEqual(len(runs), 1)

    def test_slow_handler_runs_once(self):
        server, client = self.pair()
        runs = []

        def slow(req):
            runs.append(1)
            time.sleep(0.6)
            return "done"

        server.on("slow", slow)
        self.assertEqual(client.request(server.contact_code, "slow", "get").text, "done")
        time.sleep(0.1)
        self.assertEqual(len(runs), 1)

    def test_handler_may_call_another_endpoint(self):
        front, client = self.pair()
        back = HopEndpoint(tick_ms=5)
        self.addCleanup(back.close)
        connect_in_process(front, back, 33, 44)
        back.on("stock", lambda req: {"left": 3})
        back_code = back.contact_code
        front.on("orders", lambda req: front.request(back_code, "stock", "get", timeout=5).body)

        res = client.request(front.contact_code, "orders", "create", timeout=10)
        self.assertEqual((res.status, res.json()), (200, {"left": 3}))

    def test_failing_handler_gets_three_attempts_then_500(self):
        server, client = self.pair()
        runs = []

        def broken(req):
            runs.append(time.monotonic())
            raise RuntimeError("secret database password")

        server.on("broken", broken)
        with self.assertLogs("hop_endpoint", "ERROR") as logs:
            res = client.request(server.contact_code, "broken", "get", timeout=10)
        self.assertEqual((res.status, res.body), (500, b"the handler failed"))
        time.sleep(0.2)
        self.assertEqual(len(runs), 3)
        self.assertGreaterEqual(runs[2] - runs[1], 1.0)
        self.assertIn("secret database password", "\n".join(logs.output))  # reported locally only

    def test_reply_kept_from_a_failed_attempt_is_the_same_reply(self):
        server, client = self.pair()
        kept, second = [], []

        def handler(req, reply):
            kept.append(reply)
            if len(kept) == 1:
                raise RuntimeError("attempt 1")
            kept[0](200, "first")
            try:
                reply(201, "second")
            except RuntimeError as e:
                second.append(str(e))

        server.on("svc", handler)
        with self.assertLogs("hop_endpoint", "ERROR"):
            res = client.request(server.contact_code, "svc", "get")
        self.assertEqual((res.status, res.text), (200, "first"))
        self.wait_for(lambda: len(kept) == 2 and not server._running)
        self.assertEqual(second, ["reply already sent"])

    def test_kept_reply_cannot_follow_the_500(self):
        server, client = self.pair()
        kept = []

        def broken(req, reply):
            kept.append(reply)
            raise RuntimeError("boom")

        server.on("svc", broken)
        with self.assertLogs("hop_endpoint", "ERROR"):
            self.assertEqual(client.request(server.contact_code, "svc", "get", timeout=10).status, 500)
        for reply in kept:
            with self.assertRaisesRegex(RuntimeError, "reply already sent"):
                reply(200, "too late")

    def test_unencodable_value_is_500_without_a_retry(self):
        server, client = self.pair()
        runs = []

        def returns(req):
            runs.append("return")
            return object()

        def replies(req, reply):
            runs.append("reply")
            reply(201, {1, 2})

        server.on("returns", returns)
        server.on("replies", replies)
        with self.assertLogs("hop_endpoint", "ERROR"):
            for service in ("returns", "replies"):
                res = client.request(server.contact_code, service, "get")
                self.assertEqual((res.status, res.body), (500, b"the handler failed"))
            time.sleep(0.1)
        self.assertEqual(runs, ["return", "reply"])

    def test_reply_libhop_refuses_is_logged_once_and_not_rerun(self):
        server, client = self.pair()
        runs = []

        def huge(req):
            runs.append(1)
            return bytes(17 * 1024 * 1024)

        server.on("huge", huge)
        with self.assertLogs("hop_endpoint", "ERROR") as logs:
            res = client.request(server.contact_code, "huge", "get")
            time.sleep(0.2)
        self.assertEqual((res.status, res.body), (500, b"the handler failed"))
        self.assertEqual(len(runs), 1)
        self.assertEqual(len(logs.records), 1)

    def test_unknown_services_get_404_and_free_their_queue_space(self):
        server, client = self.pair()
        server.on("known", lambda req: "ok")
        code = server.contact_code

        def call(_):
            return tuple(client.request(code, "nope", "get", timeout=20))

        # 70 in all, more than the 64 one sender may hold; 35 at a time so core admits each one.
        with ThreadPoolExecutor(35) as callers:
            statuses = list(callers.map(call, range(70)))
        self.assertEqual(statuses, [(404, b"no such service")] * 70)
        self.assertEqual(client.request(code, "known", "get").text, "ok")

    def test_handler_registered_late_answers_instead_of_404(self):
        server, client = self.pair()
        server.on("other", lambda req: "no")
        result = []
        caller = threading.Thread(
            target=lambda: result.append(client.request(server.contact_code, "late", "get", timeout=10))
        )
        caller.start()
        self.wait_for(lambda: server._unmatched)  # queued with no handler for it
        server.on("late", lambda req: "made it")
        caller.join(10)
        self.assertEqual((result[0].status, result[0].text), (200, "made it"))

    def test_eighty_calls_without_accept(self):
        server, client = self.pair()
        server.on("svc", lambda req, reply: reply(200, req.args))
        code = server.contact_code
        for i in range(80):
            res = client.request(code, "svc", "get", str(i), timeout=5)
            self.assertEqual(res.text, str(i))
        self.assertTrue(res.accept())

    def test_timeout_names_the_request_and_drops_its_late_reply(self):
        server, client = self.pair()
        release = threading.Event()
        server.on("slow", lambda req: release.wait(10) and "late")
        with self.assertRaises(HopTimeoutError) as caught:
            client.request(server.contact_code, "slow", "get", timeout=0.3)
        self.assertEqual(len(caught.exception.request_id), 32)
        self.assertIsInstance(caught.exception, TimeoutError)
        with self.refusing_accept():
            release.set()
            self.wait_for(lambda: client._try_with_node(_ffi.take_service_responses))
            time.sleep(0.05)
            self.assertIn(caught.exception.request_id, client._discard)  # kept until it is accepted
        self.wait_for(lambda: not client._discard)  # arrived, accepted, dropped
        self.assertEqual(client._try_with_node(_ffi.take_service_responses), [])

    def test_delivered_reply_whose_accept_failed_is_accepted_later(self):
        server, client = self.pair()
        server.on("svc", lambda req: "ok")
        with self.refusing_accept():
            self.assertEqual(client.request(server.contact_code, "svc", "get").text, "ok")
        self.wait_for(lambda: not client._try_with_node(_ffi.take_service_responses))

    def test_timeout_markers_expire_with_the_request(self):
        server, client = self.pair()
        server.on("silent", lambda req, reply: None)
        code = server.contact_code
        ids = []
        with mock.patch("hop_endpoint.endpoint._REQUEST_LIFETIME_MS", 50):
            for _ in range(3):
                with self.assertRaises(HopTimeoutError) as caught:
                    client.request(code, "silent", "get", timeout=0.1)
                ids.append(caught.exception.request_id)
        self.assertEqual(list(client._discard), ids[-1:])

    def refusing_accept(self):
        """The node cannot durably accept a response, as when its store fails."""
        return mock.patch.object(_ffi, "accept_service_response", return_value=False)

    def test_reply_to_an_unknown_id_stays_queued(self):
        server, client = self.pair()
        server.on("svc", lambda req: "ok")
        client.learn_contact_code(server.contact_code)
        request_id = client._with_node(  # sent, with nobody in this process waiting on it
            lambda n: _ffi.send_service_request(n, server.address_bytes, "svc", "get", b"")
        )
        self.wait_for(lambda: client._try_with_node(_ffi.take_service_responses))
        time.sleep(0.1)
        queued = client._try_with_node(_ffi.take_service_responses)
        self.assertEqual([r[1] for r in queued], [request_id])

    def test_unknown_address_raises_before_sending(self):
        _, client = self.pair()
        stranger = HopEndpoint(tick_ms=1000)
        self.addCleanup(stranger.close)
        with self.assertRaises(UnknownIdentity):
            client.request(stranger.address, "svc", "get", timeout=0.1)
        self.assertEqual(client._pending, {})

    def test_close_while_a_handler_runs(self):
        server, client = self.pair()
        entered, release = threading.Event(), threading.Event()
        outcome = []

        def handler(req, reply):
            entered.set()
            release.wait(5)
            try:
                reply(200, "too late")
            except RuntimeError as e:
                outcome.append(str(e))

        server.on("svc", handler)
        code = server.contact_code
        errors = []

        def call():
            try:
                client.request(code, "svc", "get", timeout=10)
            except RuntimeError as e:
                errors.append(str(e))

        caller = threading.Thread(target=call)
        caller.start()
        self.assertTrue(entered.wait(5))
        server.close()
        release.set()
        self.wait_for(lambda: outcome)
        self.assertEqual(outcome, ["endpoint is closed"])
        client.close()
        caller.join(5)
        self.assertEqual(errors, ["endpoint is closed"])

    def wait_for(self, condition, timeout=5.0):
        end = time.monotonic() + timeout
        while not condition():
            self.assertLess(time.monotonic(), end, "condition never became true")
            time.sleep(0.01)


if __name__ == "__main__":
    unittest.main()
