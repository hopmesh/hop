"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const { HpsBatcher, encodeHpsEnvelopes, decodeHpsEnvelopes, subscribeHpsEnvelopes, HPS_MAX_BATCH_BYTES } = require("../lib/envelope.js");
const { HopNode } = require("../lib/node.js");

const frame = (value = 1) => encodeHpsEnvelopes({ type: "t", value });
const tick = () => new Promise((resolve) => setImmediate(resolve));

test("framing enforces size and rejects bad encodings", () => {
  assert.deepEqual(decodeHpsEnvelopes(encodeHpsEnvelopes([])), []);
  assert.throws(() => encodeHpsEnvelopes({ type: 4, value: 1 }), TypeError);
  assert.throws(() => encodeHpsEnvelopes({ type: "x".repeat(256), value: 1 }), RangeError);
  assert.throws(() => encodeHpsEnvelopes({ type: "x", value: new Uint8Array(HPS_MAX_BATCH_BYTES) }), RangeError);
  assert.throws(() => decodeHpsEnvelopes(Uint8Array.of(72, 69, 2, 0, 0)));
  assert.throws(() => decodeHpsEnvelopes(Uint8Array.of(72, 69, 1, 0, 1, 2, 0, 0, 0, 0, 0)));
  assert.throws(() => decodeHpsEnvelopes(Uint8Array.of(72, 69, 1, 0, 1, 0, 1, 255, 0, 0, 0, 0)));
  assert.throws(() => decodeHpsEnvelopes(Uint8Array.of(72, 69, 1, 0, 1, 1, 0, 0, 0, 0, 1, 255)));
  assert.throws(() => decodeHpsEnvelopes(Uint8Array.of(72, 69, 1, 0, 0, 42)));
});

test("a subscription bounds queued publications and leaves unmatched paths untouched", async () => {
  let callback;
  let release;
  const accepted = [];
  const handled = [];
  const node = {
    onHpsMessage(cb) { callback = cb; return { remove() {} }; },
    async acceptHpsMessage(id) { accepted.push(id[0]); return true; },
  };
  const gate = new Promise((resolve) => { release = resolve; });
  const sub = subscribeHpsEnvelopes(node, { path: "yes", maxInFlight: 1 }, async (event) => { handled.push(event.id[0]); await gate; });
  const msg = (id, path) => ({ id: Uint8Array.of(id), body: frame(), path, sender: "s" });
  callback(msg(1, "no"));
  callback(msg(2, "yes"));
  callback(msg(3, "yes"));
  release();
  await tick();
  assert.deepEqual(handled, [2]);
  assert.deepEqual(accepted, [2]);
  callback(msg(3, "yes"));
  await tick();
  assert.deepEqual(accepted, [2, 3]);
  sub.remove();
  callback(msg(4, "yes"));
  await tick();
  assert.deepEqual(accepted, [2, 3]);
});

test("removing a subscription during a handler does not accept its publication", async () => {
  let callback;
  let release;
  let accepted = 0;
  const node = { onHpsMessage(cb) { callback = cb; return { remove() {} }; }, async acceptHpsMessage() { accepted++; return true; } };
  const gate = new Promise((resolve) => { release = resolve; });
  const sub = subscribeHpsEnvelopes(node, {}, () => gate);
  callback({ id: Uint8Array.of(1), path: "p", sender: "s", body: frame() });
  sub.remove();
  release();
  await tick();
  assert.equal(accepted, 0);
});

test("reporting failures cannot prevent malformed acceptance", async () => {
  let callback;
  let accepted = 0;
  const node = { onHpsMessage(cb) { callback = cb; return { remove() {} }; }, async acceptHpsMessage() { accepted++; return true; } };
  subscribeHpsEnvelopes(node, {}, () => {}, () => { throw new Error("reporter failed"); });
  callback({ id: Uint8Array.of(1), path: "p", sender: "s", body: Uint8Array.of(72, 69, 1) });
  await tick();
  assert.equal(accepted, 1);
  assert.throws(() => subscribeHpsEnvelopes(node, { maxInFlight: 0 }, () => {}), RangeError);
});

test("batch byte limits, concurrent flushes and native-facing node methods", async () => {
  let release;
  let calls = 0;
  const gate = new Promise((resolve) => { release = resolve; });
  const batch = new HpsBatcher({ async hpsPublish() { calls++; await gate; return Uint8Array.of(1); } }, "p", { maxBytes: 13, maxCount: 4, maxQueued: 2 });
  assert.throws(() => batch.push({ type: "large", value: "exceeds" }), RangeError);
  assert.equal(batch.push({ type: "t", value: 1 }), true);
  assert.equal(batch.push({ type: "t", value: 2 }), true);
  const first = batch.flush();
  assert.equal(batch.flush(), first);
  release();
  await first;
  assert.equal(calls, 2);
  assert.throws(() => new HpsBatcher({}, "p", { maxBytes: HPS_MAX_BATCH_BYTES + 1 }), RangeError);
  const native = { async hpsPublish(_handle, path, body) { assert.equal(path, "p"); assert.ok(body); return null; } };
  const node = new HopNode(native, { addListener() { return { remove() {} }; } }, 1);
  assert.equal(await node.hpsPublishEnvelope("p", { type: "t", value: 1 }), null);
  assert.ok(node.hpsBatcher("p") instanceof HpsBatcher);
  const sub = node.onHpsEnvelope({}, () => {});
  sub.remove();
  sub.remove();
});
