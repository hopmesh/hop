// hops:// the easy way: `node.on(service, handler)` answers by returning a value, and `node.request()`
// resolves with the reply. It is all JavaScript, built on the request and response events the native
// pump already emits, so neither native module knows about it.

import { asBytes, bytesToUtf8, toBase64, utf8ToBytes } from "./base64";
import type { HopNode, Subscription } from "./node";
import type {
  HopHandler,
  HopRequestOptions,
  HopResponse,
  HopServiceRequest,
  HopServiceResponse,
} from "./types";

const DEFAULT_TIMEOUT_MS = 15_000;
const UNKNOWN_SERVICE_AFTER_MS = 2_000;
const LAST_RETRY_AFTER_MS = 1_000;
/** Bounds on what is remembered about requests nothing has answered and replies nobody waited for. */
const MAX_HELD = 256;
const MAX_EXPIRED = 1_024;
const FAILED = "the handler failed";

/** React Native and Node disagree on what `setTimeout` returns, so the handle is whatever it is. */
type Timer = ReturnType<typeof setTimeout>;

/** A reply with a status other than 200. Make one with `reply(status, body)` and return it. */
export class HopReply {
  constructor(
    readonly status: number,
    readonly body?: unknown,
  ) {}
}

/** Return this from a handler to choose the status: `return reply(409, { error: "sold out" })`. */
export function reply(status: number, body?: unknown): HopReply {
  return new HopReply(status, body);
}

/** No reply arrived in time. The request is NOT cancelled and may still be handled. */
export class HopTimeoutError extends Error {
  constructor(
    /** The 32-byte id of the request that is still outstanding. */
    readonly requestId: Uint8Array,
    timeoutMs: number,
  ) {
    super(`no reply within ${timeoutMs} ms`);
    this.name = "HopTimeoutError";
  }
}

/** Bytes for a request or reply body: bytes as they are, text as UTF-8, anything else as JSON. */
function encodeBody(body: unknown): Uint8Array {
  if (body === undefined || body === null) return new Uint8Array(0);
  if (typeof body === "string" || body instanceof Uint8Array) return asBytes(body);
  const json = JSON.stringify(body);
  if (json === undefined) throw new TypeError("a Hop body must be text, bytes or a JSON value");
  return utf8ToBytes(json);
}

function encodeReply(value: unknown): { status: number; body: Uint8Array } {
  const answer =
    value instanceof HopReply ? value : new HopReply(value === undefined || value === null ? 204 : 200, value);
  if (!Number.isInteger(answer.status) || answer.status < 0 || answer.status > 65535) {
    throw new RangeError(`status must be an integer between 0 and 65535, got ${answer.status}`);
  }
  return { status: answer.status, body: encodeBody(answer.body) };
}

function readable<T extends object>(value: T, bytes: Uint8Array) {
  return {
    ...value,
    text: (): string => bytesToUtf8(bytes),
    json: <J = any>(): J => JSON.parse(bytesToUtf8(bytes)) as J,
  };
}

/** What `HopServices` needs from its node beyond the public methods. */
export interface HopServicesHost {
  isClosed(): boolean;
  /** True while the app has its own `onServiceRequest`, which then decides about unknown services. */
  hasRequestListener(): boolean;
  onRequest(cb: (request: HopServiceRequest) => void): Subscription;
  onResponse(cb: (response: HopServiceResponse) => void): Subscription;
  toBase58(address: Uint8Array): Promise<string>;
}

interface Held {
  readonly request: HopServiceRequest;
  running: boolean;
  /** The app answered, accepted or rejected this request itself, so nothing is sent for it here. */
  taken: boolean;
  unknownTimer?: Timer;
}

interface Waiter {
  resolve(response: HopResponse): void;
  reject(error: Error): void;
  timer: Timer;
}

export class HopServices {
  /** The pump interval, which is how long the second handler attempt waits. */
  tickMs = 250;

  private readonly handlers = new Map<string, HopHandler>();
  /** Requests seen and not yet finished, by id. It is also what stops one running twice. */
  private readonly held = new Map<string, Held>();
  private readonly retryTimers = new Set<Timer>();
  private readonly waiting = new Map<string, Waiter>();
  private readonly expired = new Set<string>();
  /** Replies that beat their request id back across the bridge. */
  private readonly early = new Map<string, HopServiceResponse>();
  private sending = 0;
  private listeningForRequests = false;
  private listeningForResponses = false;

  constructor(
    private readonly node: HopNode,
    private readonly host: HopServicesHost,
  ) {}

  // ---- serving ----

  /** Collect requests, so one that arrives before its handler is registered is not missed. */
  listen(): void {
    if (this.listeningForRequests) return;
    this.listeningForRequests = true;
    this.host.onRequest((request) => this.receive(request));
  }

  on(service: string, handler: HopHandler): Subscription {
    this.listen();
    this.handlers.set(service, handler);
    for (const [key, held] of this.held) {
      if (held.running) continue;
      if (held.request.service === service) void this.run(key, held, handler);
      else this.expectHandler(key, held);
    }
    return {
      remove: () => {
        if (this.handlers.get(service) === handler) this.handlers.delete(service);
      },
    };
  }

  /** The app dealt with a request itself: the first reply wins. */
  takenOver(requestId: Uint8Array): void {
    const key = toBase64(requestId);
    const held = this.held.get(key);
    if (!held) return;
    held.taken = true;
    if (!held.running) this.forget(key, held);
  }

  private receive(request: HopServiceRequest): void {
    const key = toBase64(request.requestId);
    if (this.held.has(key)) return;
    const held: Held = { request, running: false, taken: false };
    this.held.set(key, held);
    const handler = this.handlers.get(request.service);
    if (handler) {
      void this.run(key, held, handler);
      return;
    }
    if (this.handlers.size > 0) this.expectHandler(key, held);
    if (this.held.size > MAX_HELD) {
      for (const [oldest, entry] of this.held) {
        if (entry.running) continue;
        this.forget(oldest, entry);
        break;
      }
    }
  }

  /** Answer 404 unless a handler for this service turns up in time. */
  private expectHandler(key: string, held: Held): void {
    if (held.unknownTimer !== undefined) return;
    held.unknownTimer = setTimeout(() => {
      held.running = true;
      if (this.host.hasRequestListener()) this.forget(key, held);
      else void this.send(key, held, 404, utf8ToBytes("no such service"));
    }, UNKNOWN_SERVICE_AFTER_MS);
  }

  private forget(key: string, held: Held): void {
    clearTimeout(held.unknownTimer);
    this.held.delete(key);
  }

  private async run(key: string, held: Held, handler: HopHandler): Promise<void> {
    held.running = true;
    clearTimeout(held.unknownTimer);
    const { request } = held;
    const waits = [0, this.tickMs, LAST_RETRY_AFTER_MS];
    let result: unknown;
    for (let attempt = 0; attempt < waits.length; attempt += 1) {
      if (waits[attempt] > 0) await this.pause(waits[attempt]);
      if (this.host.isClosed() || held.taken) return this.forget(key, held);
      try {
        result = await handler(readable(request, request.args));
        break;
      } catch (error) {
        if (attempt < waits.length - 1) continue;
        console.error(`hop: the ${request.service} handler failed`, error);
        return this.send(key, held, 500, utf8ToBytes(FAILED));
      }
    }
    let answer: { status: number; body: Uint8Array };
    try {
      answer = encodeReply(result);
    } catch (error) {
      console.error(`hop: the reply from ${request.service} cannot be encoded`, error);
      answer = { status: 500, body: utf8ToBytes(FAILED) };
    }
    return this.send(key, held, answer.status, answer.body);
  }

  private pause(ms: number): Promise<void> {
    return new Promise((resolve) => {
      const timer = setTimeout(() => {
        this.retryTimers.delete(timer);
        resolve();
      }, ms);
      this.retryTimers.add(timer);
    });
  }

  private async send(key: string, held: Held, status: number, body: Uint8Array): Promise<void> {
    const { from, requestId, service } = held.request;
    try {
      if (this.host.isClosed() || held.taken) return;
      if (!(await this.node.sendServiceResponse({ to: from, forRequestId: requestId, status, body }))) {
        console.error(`hop: the reply from ${service} was refused and was not sent`);
      }
      // The reply accepts the request in the core. This also lets the native pump forget its id.
      if (!this.host.isClosed()) await this.node.acceptServiceRequest(requestId);
    } catch (error) {
      console.error(`hop: the reply from ${service} could not be sent`, error);
    } finally {
      this.forget(key, held);
    }
  }

  // ---- calling ----

  async request({ to, service, method, body, timeoutMs = DEFAULT_TIMEOUT_MS }: HopRequestOptions): Promise<HopResponse> {
    if (!this.listeningForResponses) {
      this.listeningForResponses = true;
      this.host.onResponse((response) => this.route(response));
    }
    const args = encodeBody(body);
    let address: string;
    if (typeof to !== "string") address = await this.host.toBase58(to);
    else address = to.includes(":") ? await this.node.learnContactCode(to) : to;

    this.sending += 1;
    let answered: Promise<HopResponse>;
    try {
      const id = await this.node.sendServiceRequest({ to: address, service, method, args });
      if (id === null) throw new Error(`the request to ${service} could not be sent`);
      if (this.host.isClosed()) throw new Error("node is closed");
      answered = this.await$(id, timeoutMs);
    } finally {
      this.sending -= 1;
      if (this.sending === 0) this.early.clear();
    }
    return answered;
  }

  private await$(requestId: Uint8Array, timeoutMs: number): Promise<HopResponse> {
    const key = toBase64(requestId);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.waiting.delete(key);
        this.expired.add(key);
        if (this.expired.size > MAX_EXPIRED) this.expired.delete(this.expired.values().next().value!);
        reject(new HopTimeoutError(requestId, timeoutMs));
      }, timeoutMs);
      this.waiting.set(key, { resolve, reject, timer });
      const early = this.early.get(key);
      if (early) this.route(early);
    });
  }

  /** Every response the pump delivers comes through here. */
  private route(response: HopServiceResponse): void {
    const key = toBase64(response.forRequestId);
    const waiter = this.waiting.get(key);
    if (waiter) {
      this.waiting.delete(key);
      clearTimeout(waiter.timer);
      this.accept(response);
      waiter.resolve(readable(response, response.body));
    } else if (this.expired.delete(key)) {
      this.accept(response);
    } else if (this.sending > 0) {
      this.early.set(key, response);
    }
    // Any other id is not ours to accept: it stays queued for whoever sent that request.
  }

  private accept(response: HopServiceResponse): void {
    // A failed accept only means the core will offer the same reply again.
    this.node.acceptServiceResponse(response.forRequestId).catch(() => {});
  }

  close(): void {
    for (const held of this.held.values()) clearTimeout(held.unknownTimer);
    for (const timer of this.retryTimers) clearTimeout(timer);
    for (const waiter of this.waiting.values()) {
      clearTimeout(waiter.timer);
      waiter.reject(new Error("node is closed"));
    }
    this.held.clear();
    this.retryTimers.clear();
    this.waiting.clear();
    this.early.clear();
    this.expired.clear();
    this.handlers.clear();
  }
}
