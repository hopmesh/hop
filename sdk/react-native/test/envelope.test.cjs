"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const { HopNode } = require("../lib/node.js");
const { encodeHpsEnvelopes, decodeHpsEnvelopes, HpsBatcher } = require("../lib/envelope.js");
const { toBase64, utf8ToBytes } = require("../lib/base64.js");

function setup() {
  const listeners = new Set();
  const accepted = [];
  const published = [];
  const native = {
    acceptHpsMessage: async (_handle, id) => { accepted.push(id); return true; },
    hpsPublish: async (_handle, path, body) => { published.push({ path, body }); return toBase64(Uint8Array.of(9)); },
  };
  const emitter = {
    addListener(_name, cb) { listeners.add(cb); return { remove: () => listeners.delete(cb) }; },
    emit(message) { for (const cb of listeners) cb({ node: 1, ...message, id: toBase64(message.id), body: toBase64(message.body) }); },
  };
  return { node: new HopNode(native, emitter, 1), emitter, accepted, published };
}
const tick = () => new Promise((resolve) => setImmediate(resolve));
const message = (id, body, path = "topic") => ({ id: Uint8Array.of(id), path, sender: "alice", body });

test("frames encode bytes and JSON with network order and reject malformed content", () => {
  const frame = encodeHpsEnvelopes([{ type: "x", value: Uint8Array.of(1, 2) }, { type: "j", value: { n: 3 } }]);
  assert.deepEqual([...frame.slice(0, 14)], [0x48, 0x45, 1, 0, 2, 0, 1, 0x78, 0, 0, 0, 2, 1, 2]);
  assert.deepEqual(decodeHpsEnvelopes(frame), [{ type: "x", value: Uint8Array.of(1, 2) }, { type: "j", value: { n: 3 } }]);
  assert.equal(decodeHpsEnvelopes(utf8ToBytes("plain")), null);
  assert.throws(() => decodeHpsEnvelopes(frame.slice(0, -1)));
  assert.throws(() => encodeHpsEnvelopes({ type: "x", value: undefined }));
});

test("repeated in-flight publication is dropped and records are processed in order", async () => {
  const { node, emitter, accepted } = setup();
  let release;
  const gate = new Promise((resolve) => { release = resolve; });
  const seen = [];
  node.onHpsEnvelope({}, async (event) => {
    seen.push([event.type, event.index, event.count, event.path, event.sender]);
    if (event.index === 0) await gate;
  });
  const msg = message(1, encodeHpsEnvelopes([{ type: "a", value: 1 }, { type: "b", value: 2 }]));
  emitter.emit(msg);
  emitter.emit(msg);
  assert.equal(seen.length, 1);
  assert.equal(accepted.length, 0);
  release();
  await tick();
  assert.deepEqual(seen, [["a", 0, 2, "topic", "alice"], ["b", 1, 2, "topic", "alice"]]);
  assert.deepEqual(accepted, [toBase64(msg.id)]);
});

test("throwing handler is reported, not accepted, and redelivery can succeed", async () => {
  const { node, emitter, accepted } = setup();
  const errors = [];
  let calls = 0;
  node.onHpsEnvelope({ path: "topic" }, () => { if (++calls === 1) throw new Error("failure"); }, (error) => errors.push(error.message));
  const msg = message(1, encodeHpsEnvelopes({ type: "x", value: true }));
  emitter.emit(msg);
  await tick();
  assert.deepEqual(errors, ["failure"]);
  assert.equal(accepted.length, 0);
  emitter.emit(msg);
  await tick();
  assert.equal(calls, 2);
  assert.deepEqual(accepted, [toBase64(msg.id)]);
});

test("malformed frames are reported and accepted, plain bodies remain for the ordinary handler", async () => {
  const { node, emitter, accepted } = setup();
  const errors = [];
  const plain = [];
  node.onHpsMessage((msg) => { if (msg.body[0] !== 0x48) plain.push(msg.body); });
  node.onHpsEnvelope({}, () => assert.fail("no record expected"), (err) => errors.push(err));
  emitter.emit(message(1, Uint8Array.of(0x48, 0x45, 1)));
  emitter.emit(message(2, utf8ToBytes("plain")));
  await tick();
  assert.equal(errors.length, 1);
  assert.deepEqual(accepted, [toBase64(Uint8Array.of(1))]);
  assert.equal(plain.length, 1);
});

test("a full batcher rejects new records and flushes bounded ordered batches", async () => {
  const calls = [];
  const node = { hpsPublish: async (path, frame) => { calls.push({ path, records: decodeHpsEnvelopes(frame) }); return Uint8Array.of(1); } };
  const batcher = new HpsBatcher(node, "topic", { maxBytes: 100, maxCount: 2, maxDelayMs: 10000, maxQueued: 3 });
  assert.equal(batcher.push({ type: "x", value: 1 }), true);
  assert.equal(batcher.push({ type: "x", value: 2 }), true);
  assert.equal(batcher.push({ type: "x", value: 3 }), true);
  assert.equal(batcher.push({ type: "x", value: 4 }), false);
  await batcher.flush();
  assert.deepEqual(calls.map((call) => call.records.map((record) => record.value)), [[1, 2], [3]]);
  assert.ok(calls.every((call) => call.path === "topic"));
});

test("a failed batch stays queued and can be retried", async () => {
  let count = 0;
  const batcher = new HpsBatcher({ hpsPublish: async () => ++count === 1 ? null : Uint8Array.of(1) }, "topic", { maxQueued: 1, maxDelayMs: 10000 });
  batcher.push({ type: "x", value: 1 });
  await assert.rejects(batcher.flush());
  assert.equal(batcher.push({ type: "x", value: 2 }), false);
  await batcher.flush();
  assert.equal(batcher.push({ type: "x", value: 2 }), true);
  await batcher.flush();
});
