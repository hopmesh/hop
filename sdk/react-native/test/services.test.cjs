"use strict";

// The reply contract of `node.on` and `node.request`, over a fake native module. Events are pushed by
// hand, exactly as the native pumps emit them, and every timer is mocked.

const test = require("node:test");
const assert = require("node:assert/strict");

const { HopNode } = require("../lib/node.js");
const { reply, HopTimeoutError } = require("../lib/services.js");
const { toBase64, fromBase64, bytesToUtf8 } = require("../lib/base64.js");

const id = (n) => toBase64(new Uint8Array(32).fill(n));
const b64 = (text) => Buffer.from(text).toString("base64");
const settle = () => new Promise((done) => setImmediate(done));

function setup(t, overrides = {}) {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const errors = [];
  // Node 22 reports its own MockTimers warning through console.error: keep only the SDK's lines.
  t.mock.method(console, "error", (...parts) => {
    if (String(parts[0]).startsWith("hop:")) errors.push(parts);
  });

  const listeners = new Map();
  const emit = (event, payload) => {
    for (const cb of [...(listeners.get(event) ?? [])]) cb({ node: 1, ...payload });
  };
  const emitter = {
    addListener(event, cb) {
      const set = listeners.get(event) ?? new Set();
      set.add(cb);
      listeners.set(event, set);
      return { remove: () => set.delete(cb) };
    },
  };

  const replies = [];
  const sent = [];
  const accepted = { requests: [], responses: [] };
  let requests = 100;
  const native = {
    startPump: async () => {},
    closeNode: async () => {},
    learnContactCode: async () => "learned",
    addressToBase58: async () => "encoded",
    sendServiceRequest: async (_handle, to, service, method, args) => {
      sent.push({ to, service, method, args: bytesToUtf8(fromBase64(args)) });
      return id(++requests);
    },
    sendServiceResponse: async (_handle, to, forRequestId, status, body) => {
      replies.push({ to, forRequestId, status, body: bytesToUtf8(fromBase64(body)) });
      return true;
    },
    send: async (...args) => {
      sent.push(args);
      return id(9);
    },
    acceptServiceRequest: async (_handle, requestId) => {
      accepted.requests.push(requestId);
      return false;
    },
    rejectServiceRequest: async () => true,
    acceptServiceResponse: async (_handle, requestId) => {
      accepted.responses.push(requestId);
      return true;
    },
    ...overrides,
  };
  const node = new HopNode(native, emitter, 1);
  const ask = (n, service, args = "") =>
    emit("HopMesh:serviceRequest", { from: "caller", requestId: id(n), service, method: "GET", args: b64(args) });
  const answer = (n, status, body) =>
    emit("HopMesh:serviceResponse", { from: "server", forRequestId: id(n), status, body: b64(body) });
  const tick = async (ms) => {
    await settle();
    t.mock.timers.tick(ms);
    await settle();
  };
  return { node, emit, ask, answer, tick, replies, sent, accepted, errors };
}

test("what a handler returns is the reply", async (t) => {
  const { node, ask, replies, accepted, errors } = setup(t);
  node.on("text", () => "hi");
  node.on("bytes", () => new Uint8Array([111, 107]));
  node.on("json", async (req) => ({ got: req.json().n, raw: req.text(), method: req.method }));
  node.on("nothing", () => {});
  node.on("status", () => reply(409, { error: "sold out" }));
  node.on("bare", () => reply(202));

  ["text", "bytes", "json", "nothing", "status", "bare"].forEach((service, n) => ask(n + 1, service, '{"n":7}'));
  await settle();

  assert.deepEqual(
    replies.map((r) => [r.to, r.forRequestId, r.status, r.body]),
    [
      ["caller", id(1), 200, "hi"],
      ["caller", id(2), 200, "ok"],
      ["caller", id(3), 200, JSON.stringify({ got: 7, raw: '{"n":7}', method: "GET" })],
      ["caller", id(4), 204, ""],
      ["caller", id(5), 409, '{"error":"sold out"}'],
      ["caller", id(6), 202, ""],
    ],
  );
  assert.equal(accepted.requests.length, 6);
  assert.equal(errors.length, 0);
});

test("a handler slower than the pump runs once, however often the request is emitted", async (t) => {
  const { node, ask, tick, replies } = setup(t);
  let runs = 0;
  node.on("slow", () => {
    runs += 1;
    return new Promise((done) => setTimeout(() => done("done"), 600));
  });
  await node.start();
  ask(1, "slow");
  await tick(250);
  ask(1, "slow"); // stopping and starting the pump makes the native side emit it again
  await tick(250);
  ask(1, "slow");
  await tick(100);

  assert.equal(runs, 1);
  assert.deepEqual(replies.map((r) => [r.status, r.body]), [[200, "done"]]);
});

test("a failing handler gets three attempts, then the caller gets 500 without the reason", async (t) => {
  const { node, ask, tick, replies, errors } = setup(t);
  let runs = 0;
  node.on("broken", () => {
    runs += 1;
    throw new Error("secret detail");
  });
  await node.start(100);
  ask(1, "broken");
  await settle();
  assert.equal(runs, 1);
  await tick(100);
  assert.equal(runs, 2);
  await tick(999);
  assert.equal(runs, 2);
  await tick(1);
  assert.equal(runs, 3);
  await tick(5000);

  assert.equal(runs, 3);
  assert.deepEqual(replies.map((r) => [r.status, r.body]), [[500, "the handler failed"]]);
  assert.equal(errors.length, 1);
});

test("a handler that recovers on a retry replies normally", async (t) => {
  const { node, ask, tick, replies } = setup(t);
  let runs = 0;
  node.on("flaky", async () => {
    if (++runs === 1) throw new Error("not yet");
    return "ok";
  });
  ask(1, "flaky");
  await tick(250);
  assert.equal(runs, 2);
  assert.deepEqual(replies.map((r) => [r.status, r.body]), [[200, "ok"]]);
});

test("a value that cannot be encoded is 500 with no retry", async (t) => {
  const { node, ask, tick, replies } = setup(t);
  let runs = 0;
  const cycle = {};
  cycle.self = cycle;
  node.on("cycle", () => (runs++, cycle));
  node.on("function", () => (runs++, () => {}));
  node.on("status", () => (runs++, reply(70000, "x")));
  ask(1, "cycle");
  ask(2, "function");
  ask(3, "status");
  await tick(5000);

  assert.equal(runs, 3);
  assert.deepEqual(replies.map((r) => [r.status, r.body]), Array(3).fill([500, "the handler failed"]));
});

test("a refused or failing send is logged once and the handler does not run again", async (t) => {
  let sends = 0;
  const { node, ask, tick, accepted, errors } = setup(t, {
    sendServiceResponse: async () => {
      if (++sends === 2) throw new Error("bridge gone");
      return false;
    },
  });
  let runs = 0;
  node.on("big", () => (runs++, "x"));
  ask(1, "big");
  await tick(5000);
  assert.equal(errors.length, 1);
  assert.deepEqual(accepted.requests, [id(1)]);

  ask(2, "big");
  await tick(5000);
  assert.equal(errors.length, 2);
  assert.equal(runs, 2);
});

test("an unknown service gets 404 after two seconds", async (t) => {
  const { node, ask, tick, replies } = setup(t);
  node.on("known", () => "yes");
  ask(1, "missing");
  await tick(1999);
  assert.equal(replies.length, 0);
  await tick(1);
  assert.deepEqual(replies.map((r) => [r.status, r.body]), [[404, "no such service"]]);

  ask(2, "known");
  await settle();
  assert.equal(replies.at(-1).status, 200);
});

test("a handler registered just after a restart still answers", async (t) => {
  const { node, ask, tick, replies } = setup(t);
  await node.start();
  ask(1, "late");
  ask(2, "other");
  await tick(5000);
  assert.equal(replies.length, 0, "no handler at all: nothing is answered");

  node.on("first", () => "");
  ask(3, "late");
  await tick(1000);
  node.on("late", () => "made it");
  await settle();
  assert.deepEqual(replies.map((r) => [r.forRequestId, r.body]), [[id(1), "made it"], [id(3), "made it"]]);

  await tick(5000);
  assert.deepEqual(replies.at(-1), { to: "caller", forRequestId: id(2), status: 404, body: "no such service" });
});

test("an app with its own onServiceRequest decides about other services", async (t) => {
  const { node, ask, tick, replies } = setup(t);
  const seen = [];
  const raw = node.onServiceRequest((req) => seen.push(req.service));
  node.on("known", () => "yes");
  ask(1, "manual");
  await tick(5000);
  assert.deepEqual(seen, ["manual"]);
  assert.equal(replies.length, 0);

  raw.remove();
  ask(2, "manual");
  await tick(2000);
  assert.deepEqual(replies.map((r) => r.status), [404]);
});

test("a removed handler stops answering", async (t) => {
  const { node, ask, tick, replies } = setup(t);
  const first = node.on("s", () => "one");
  node.on("s", () => "two");
  first.remove(); // already replaced, so the newer handler stays
  ask(1, "s");
  await settle();
  const second = node.on("t", () => "t");
  second.remove();
  ask(2, "t");
  await tick(2000);
  assert.deepEqual(replies.map((r) => [r.status, r.body]), [[200, "two"], [404, "no such service"]]);
});

test("the first reply wins when the app answers by hand", async (t) => {
  const { node, ask, tick, replies } = setup(t);
  node.on("manual", async (req) => {
    await node.sendServiceResponse({ to: req.from, forRequestId: req.requestId, status: 201, body: "mine" });
    return "ignored";
  });
  ask(1, "manual");
  await settle();
  assert.deepEqual(replies.map((r) => [r.status, r.body]), [[201, "mine"]]);

  // Accepting or rejecting it by hand before any handler exists takes it over too.
  await node.start();
  ask(2, "gone");
  ask(3, "gone");
  await node.acceptServiceRequest(fromBase64(id(2)));
  await node.rejectServiceRequest(fromBase64(id(3)));
  node.on("gone", () => "late");
  await tick(5000);
  assert.equal(replies.length, 1);
});

test("requests nothing handles are bounded, oldest first", async (t) => {
  const { node, emit, replies } = setup(t);
  await node.start();
  for (let n = 0; n < 257; n += 1) {
    const requestId = toBase64(new Uint8Array(new Uint32Array(8).fill(n).buffer));
    emit("HopMesh:serviceRequest", { from: "c", requestId, service: `s${n}`, method: "m", args: "" });
  }
  node.on("s0", () => "evicted");
  node.on("s256", () => "kept");
  await settle();
  assert.deepEqual(replies.map((r) => r.body), ["kept"]);
});

test("closing while a handler runs or waits to retry sends nothing", async (t) => {
  const { node, ask, tick, replies, errors } = setup(t);
  let finish;
  let runs = 0;
  node.on("slow", () => new Promise((done) => (finish = done)));
  node.on("broken", () => {
    runs += 1;
    throw new Error("no");
  });
  ask(1, "slow");
  ask(2, "broken");
  ask(3, "missing");
  await settle();
  await node.close();
  finish("late");
  await tick(5000);
  assert.equal(replies.length, 0);
  assert.equal(runs, 1);
  assert.equal(errors.length, 0);
  assert.throws(() => node.on("x", () => ""), /closed/);
  await assert.rejects(node.request({ to: "a", service: "s", method: "m" }), /closed/);
});

test("request learns a contact code, encodes the body and accepts the reply", async (t) => {
  const { node, answer, sent, accepted } = setup(t);
  const first = node.request({ to: "hop2:code", service: "parts", method: "reserve", body: { qty: 2 } });
  await settle();
  answer(101, 409, '{"error":"only 3 left"}');
  const res = await first;
  assert.equal(res.status, 409);
  assert.equal(res.from, "server");
  assert.deepEqual(res.json(), { error: "only 3 left" });
  assert.equal(res.text(), '{"error":"only 3 left"}');
  assert.deepEqual(sent[0], { to: "learned", service: "parts", method: "reserve", args: '{"qty":2}' });
  assert.deepEqual(accepted.responses, [id(101)]);

  const second = node.request({ to: new Uint8Array(32), service: "s", method: "m" });
  await settle();
  const third = node.request({ to: "base58", service: "s", method: "m", body: "text" });
  await settle();
  answer(103, 200, "third");
  answer(102, 200, "second");
  assert.equal((await second).text(), "second");
  assert.equal((await third).text(), "third");
  assert.deepEqual(sent.slice(1).map((s) => [s.to, s.args]), [["encoded", ""], ["base58", "text"]]);
});

test("a reply that beats its request id across the bridge is not lost", async (t) => {
  let finish;
  const { node, answer, accepted } = setup(t, {
    sendServiceRequest: () => new Promise((done) => (finish = done)),
  });
  const pending = node.request({ to: "a", service: "s", method: "m" });
  await settle();
  answer(5, 200, "early");
  finish(id(5));
  assert.equal((await pending).text(), "early");
  assert.deepEqual(accepted.responses, [id(5)]);
});

test("a timeout is typed, keeps the request id, and only its own late reply is accepted", async (t) => {
  const { node, answer, tick, accepted } = setup(t, {
    acceptServiceResponse: async (_handle, requestId) => {
      accepted.responses.push(requestId);
      throw new Error("try again");
    },
  });
  const failed = assert.rejects(node.request({ to: "a", service: "s", method: "m" }), (error) => {
    assert.ok(error instanceof HopTimeoutError);
    assert.equal(error.name, "HopTimeoutError");
    assert.equal(toBase64(error.requestId), id(101));
    return true;
  });
  await tick(14999);
  await tick(1);
  await failed;

  answer(77, 200, "somebody else's");
  assert.deepEqual(accepted.responses, [], "an unknown id stays queued");
  answer(101, 200, "late");
  await settle();
  assert.deepEqual(accepted.responses, [id(101)]);
});

test("old timed-out ids are forgotten first", async (t) => {
  const { node, answer, tick, accepted } = setup(t);
  let requests = 0;
  node.sendServiceRequest = async () => new Uint8Array(new Uint32Array(8).fill(++requests).buffer);
  const all = [];
  for (let n = 0; n < 1025; n += 1) {
    all.push(assert.rejects(node.request({ to: "a", service: "s", method: "m", timeoutMs: 10 }), HopTimeoutError));
  }
  await tick(10);
  await Promise.all(all);
  answer(1, 200, "not an id this process used");
  assert.deepEqual(accepted.responses, []);
});

test("a request that cannot be sent fails at once", async (t) => {
  const { node } = setup(t, { sendServiceRequest: async () => null });
  await assert.rejects(node.request({ to: "bad", service: "s", method: "m" }), /could not be sent/);
});

test("close rejects a waiting request, and one that was still being sent", async (t) => {
  let finish;
  let calls = 0;
  const { node } = setup(t, {
    sendServiceRequest: async () => {
      calls += 1;
      return calls === 1 ? id(1) : new Promise((done) => (finish = done));
    },
  });
  const waiting = assert.rejects(node.request({ to: "a", service: "s", method: "m" }), /closed/);
  await settle();
  const sending = assert.rejects(node.request({ to: "a", service: "s", method: "m" }), /closed/);
  await settle();
  await node.close();
  finish(id(2));
  await Promise.all([waiting, sending]);
});

test("reply sends a new message to the sender", async (t) => {
  const { node, sent } = setup(t);
  await node.reply({ from: "them" }, "re: hello");
  await node.reply({ from: "them" }, "{}", "application/json");
  assert.deepEqual(sent, [
    [1, "them", "text/plain", b64("re: hello"), false],
    [1, "them", "application/json", b64("{}"), false],
  ]);
});
