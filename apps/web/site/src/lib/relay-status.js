// Decides what /status/ says about the relay. Pure functions: the network, the clock and the
// timers are passed in, so test/relay-status.test.mjs can drive every state without a network.

export const DEFAULT_HEALTH_URL = 'https://relay.hopme.sh/healthz';

// The relay names itself. The load balancer can send this address to another service, so a 200
// alone proves nothing: only this header value makes a reply the relay's.
export const SERVICE_HEADER = 'X-Hop-Service';
export const RELAY_SERVICE = 'hop-relayd';

export const REQUEST_TIMEOUT_MS = 30_000; // the relay scales to zero, so a first reply can be slow
export const NOT_READY_RETRIES = 3;
export const RETRY_DELAY_MS = 3_000;
export const OLD_AFTER_MS = 5 * 60_000;

/** One request that gives up after REQUEST_TIMEOUT_MS. Resolves to null when it fails. */
async function request(env, init) {
  const controller = new AbortController();
  const timer = env.setTimeout(() => controller.abort(), REQUEST_TIMEOUT_MS);
  try {
    return await env.fetch(env.url, {
      cache: 'no-store',
      credentials: 'omit',
      redirect: 'follow',
      ...init,
      signal: controller.signal,
    });
  } catch {
    return null;
  } finally {
    env.clearTimeout(timer);
  }
}

async function readState(env) {
  for (let retries = 0; ; retries += 1) {
    const reply = await request(env, { mode: 'cors' });
    if (!reply) {
      // The browser hides why a cross-origin request failed. A no-cors request that succeeds means
      // something is there but does not let this page read it, which the relay always does.
      const opaque = await request(env, { mode: 'no-cors' });
      return opaque ? 'not_relay' : 'unreachable';
    }
    if (reply.headers.get(SERVICE_HEADER) !== RELAY_SERVICE) return 'not_relay';
    if (reply.status === 200) return 'answering';
    // The relay itself, but not a 200. Its contract has only 503 here.
    if (retries === NOT_READY_RETRIES) return 'not_ready';
    await new Promise((resolve) => env.setTimeout(resolve, RETRY_DELAY_MS));
  }
}

/**
 * Checks the relay once.
 * env: { url, fetch, now, setTimeout, clearTimeout }
 * Resolves to { state, at }: at is when the answer was known, in epoch milliseconds.
 */
export async function checkRelay(env) {
  const state = await readState(env);
  return { state, at: env.now() };
}

/** The state to show now. A result turns `old` once it is more than five minutes old. */
export function shownState(result, now) {
  if (!result) return 'checking';
  return now - result.at > OLD_AFTER_MS ? 'old' : result.state;
}

/** The sentence for a state. `time` is the already formatted time of the result. */
export function stateText(state, time) {
  switch (state) {
    case 'checking':
      return 'Checking the relay.';
    case 'answering':
      return `The relay answered at ${time}.`;
    case 'not_ready':
      return 'The relay answered but is not ready to carry messages.';
    case 'not_relay':
      return "Something answered at the relay's address, but it was not the relay.";
    case 'unreachable':
      return 'Your browser could not reach the relay. Your own connection can cause this too.';
    case 'old':
      return `This result is from ${time}. Check again.`;
    default:
      throw new Error(`unknown relay state: ${state}`);
  }
}

/** Clock time of a result, with the date added once the day has changed. */
export function formatTime(at, now, locale, timeZone) {
  const day = (ms) => new Date(ms).toLocaleDateString('en-CA', { timeZone });
  const sameDay = day(at) === day(now);
  return new Date(at).toLocaleString(locale, {
    timeZone,
    ...(sameDay ? {} : { month: 'short', day: 'numeric' }),
    hour: 'numeric',
    minute: '2-digit',
  });
}
