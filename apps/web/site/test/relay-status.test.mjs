import test from 'node:test';
import assert from 'node:assert/strict';
import {
  DEFAULT_HEALTH_URL,
  OLD_AFTER_MS,
  checkRelay,
  formatTime,
  shownState,
  stateText,
} from '../src/lib/relay-status.js';

const T0 = Date.UTC(2026, 11, 22, 19, 43, 0);
const RELAY = { 'X-Hop-Service': 'hop-relayd' };
const reply = (status, headers = {}) => () => new Response('ok', { status, headers });
const fail = () => { throw new TypeError('Failed to fetch'); };
// A server that accepts the connection and never replies: only an abort ends it.
const hang = (signal) => new Promise((_, reject) => {
  signal.addEventListener('abort', () => reject(signal.reason), { once: true });
});

/**
 * Runs checkRelay on a fake clock that jumps to the next timer whenever the code is idle.
 * Each step answers one request; `calls` records when each request was made, and how.
 */
async function run(...steps) {
  let now = T0;
  let nextId = 1;
  const timers = new Map();
  const calls = [];
  const env = {
    url: DEFAULT_HEALTH_URL,
    now: () => now,
    setTimeout: (fn, ms) => { timers.set(nextId, { fn, due: now + ms }); return nextId++; },
    clearTimeout: (id) => { timers.delete(id); },
    fetch: async (url, init) => {
      calls.push({ url, mode: init.mode, redirect: init.redirect, cache: init.cache, after: now - T0 });
      const step = steps.shift();
      assert.ok(step, `unexpected request number ${calls.length}`);
      return step(init.signal);
    },
  };

  let result;
  let error;
  checkRelay(env).then((value) => { result = value; }, (reason) => { error = reason; });
  for (;;) {
    await new Promise(setImmediate);
    if (error) throw error;
    if (result) break;
    const [id, timer] = [...timers].sort((a, b) => a[1].due - b[1].due)[0] ?? [];
    assert.ok(timer, 'the check is waiting on nothing');
    timers.delete(id);
    now = timer.due;
    timer.fn();
  }
  assert.equal(steps.length, 0, 'every expected request was made');
  assert.equal(timers.size, 0, 'no timer is left running');
  return { ...result, calls };
}

test('answering: 200 from hop-relayd, in one request', async () => {
  const { state, at, calls } = await run(reply(200, RELAY));
  assert.equal(state, 'answering');
  assert.equal(at, T0);
  assert.deepEqual(calls, [
    { url: DEFAULT_HEALTH_URL, mode: 'cors', redirect: 'follow', cache: 'no-store', after: 0 },
  ]);
});

test('not_ready: 503 from hop-relayd is retried three times, three seconds apart', async () => {
  const busy = reply(503, RELAY);
  const { state, at, calls } = await run(busy, busy, busy, busy);
  assert.equal(state, 'not_ready');
  assert.deepEqual(calls.map((c) => c.after), [0, 3000, 6000, 9000]);
  assert.equal(at, T0 + 9000, 'the result carries the time of the last reply');
});

test('a relay that becomes ready during the retries is answering', async () => {
  const { state, calls } = await run(reply(503, RELAY), reply(503, RELAY), reply(200, RELAY));
  assert.equal(state, 'answering');
  assert.equal(calls.length, 3);
});

test('not_relay: a readable reply without the header, which is not retried', async () => {
  assert.equal((await run(reply(200))).state, 'not_relay');
  assert.equal((await run(reply(503))).state, 'not_relay');
});

test('not_relay: only the no-cors request succeeds', async () => {
  const opaque = () => ({ type: 'opaque', status: 0, headers: new Headers() });
  const { state, calls } = await run(fail, opaque);
  assert.equal(state, 'not_relay');
  assert.deepEqual(calls.map((c) => [c.mode, c.redirect]), [['cors', 'follow'], ['no-cors', 'follow']]);
});

test('unreachable: both requests fail', async () => {
  const { state, calls } = await run(fail, fail);
  assert.equal(state, 'unreachable');
  assert.deepEqual(calls.map((c) => c.mode), ['cors', 'no-cors']);
});

test('the first request gives up after 30 seconds', async () => {
  const { state, calls } = await run(hang, fail);
  assert.equal(state, 'unreachable');
  assert.deepEqual(calls.map((c) => c.after), [0, 30_000]);
});

test('a second request that never replies gives up too', async () => {
  const { state, at } = await run(hang, hang);
  assert.equal(state, 'unreachable');
  assert.equal(at, T0 + 60_000);
});

test('nothing reaches answering without X-Hop-Service: hop-relayd', async () => {
  const impostors = [{}, { 'X-Hop-Service': 'hop-example' }, { 'X-Hop-Service': '' }, { Server: 'hop-relayd' }];
  const opaque = () => ({ type: 'opaque', status: 0, headers: new Headers() });
  for (const headers of impostors) {
    const label = JSON.stringify(headers);
    // The first is what the live address returns while the fleet is off: a plain 200 "ok".
    assert.notEqual((await run(reply(200, headers))).state, 'answering', `200 with ${label}`);
    assert.notEqual((await run(reply(503, RELAY), reply(200, headers))).state, 'answering', `503 then 200 with ${label}`);
  }
  assert.notEqual((await run(fail, opaque)).state, 'answering', 'opaque reply');
  assert.notEqual((await run(fail, reply(200, RELAY))).state, 'answering', 'a no-cors reply is never read');
});

test('a result is old once it is more than five minutes old, whatever it said', () => {
  assert.equal(OLD_AFTER_MS, 300_000);
  for (const state of ['answering', 'not_ready', 'not_relay', 'unreachable']) {
    assert.equal(shownState({ state, at: T0 }, T0 + 300_000), state);
    assert.equal(shownState({ state, at: T0 }, T0 + 300_001), 'old');
  }
  assert.equal(shownState(null, T0), 'checking');
});

test('each state says exactly its sentence', () => {
  assert.deepEqual(
    ['answering', 'not_ready', 'not_relay', 'unreachable', 'old'].map((s) => stateText(s, '7:43 PM')),
    [
      'The relay answered at 7:43 PM.',
      'The relay answered but is not ready to carry messages.',
      "Something answered at the relay's address, but it was not the relay.",
      'Your browser could not reach the relay. Your own connection can cause this too.',
      'This result is from 7:43 PM. Check again.',
    ],
  );
});

test('the time gains its date once the day has changed', () => {
  const at = (now) => formatTime(T0, now, 'en-US', 'UTC').replace(/\u202f/g, ' ');
  assert.equal(at(T0 + 60_000), '7:43 PM');
  assert.match(at(T0 + 86_400_000), /^Dec 22.* 7:43 PM$/);
});
