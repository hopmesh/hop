import { bytesToUtf8, toBase64, utf8ToBytes } from "./base64";
import type { Subscription } from "./node";
import type { HopHpsMessage } from "./types";

const HEADER_BYTES = 5;
const RECORD_BYTES = 6;
export const HPS_DEFAULT_BATCH_BYTES = 64 * 1024;
export const HPS_MAX_BATCH_BYTES = 512 * 1024;

export interface HpsEnvelope<T = unknown> {
  readonly type: string;
  readonly value: T;
}

export interface HpsEnvelopeEvent<T = unknown> extends HpsEnvelope<T> {
  readonly id: Uint8Array;
  readonly path: string;
  readonly sender: string;
  readonly index: number;
  readonly count: number;
}

export interface HpsEnvelopeOptions {
  readonly path?: string;
  /** Maximum publications held for processing, including the one currently running. */
  readonly maxInFlight?: number;
}

export interface HpsBatchOptions {
  readonly maxBytes?: number;
  readonly maxCount?: number;
  readonly maxDelayMs?: number;
  readonly maxQueued?: number;
}

interface HpsNode {
  hpsPublish(path: string, body: Uint8Array): Promise<Uint8Array | null>;
  onHpsMessage(handler: (message: HopHpsMessage) => void): Subscription;
  acceptHpsMessage(id: Uint8Array): Promise<boolean>;
}

type EncodedRecord = { readonly type: Uint8Array; readonly payload: Uint8Array; readonly kind: number };

function integer(value: number, name: string, min: number, max: number): number {
  if (!Number.isSafeInteger(value) || value < min || value > max) {
    throw new RangeError(`${name} must be an integer between ${min} and ${max}`);
  }
  return value;
}

function encodeRecord(envelope: HpsEnvelope): EncodedRecord {
  if (typeof envelope.type !== "string") throw new TypeError("envelope type must be a string");
  const type = utf8ToBytes(envelope.type);
  integer(type.length, "envelope type length", 0, 255);
  if (envelope.value instanceof Uint8Array) return { type, payload: envelope.value.slice(), kind: 0 };
  const json = JSON.stringify(envelope.value);
  if (json === undefined) throw new TypeError("envelope value must be bytes or JSON");
  return { type, payload: utf8ToBytes(json), kind: 1 };
}

function recordSize(record: EncodedRecord): number {
  return RECORD_BYTES + record.type.length + record.payload.length;
}

function encodeRecords(records: readonly EncodedRecord[], maxBytes = HPS_MAX_BATCH_BYTES): Uint8Array {
  integer(records.length, "envelope count", 0, 65535);
  const size = records.reduce((sum, record) => sum + recordSize(record), HEADER_BYTES);
  if (size > maxBytes) throw new RangeError("HPS envelope frame exceeds the byte limit");
  const frame = new Uint8Array(size);
  const view = new DataView(frame.buffer);
  frame.set([0x48, 0x45, 1], 0);
  view.setUint16(3, records.length);
  let offset = HEADER_BYTES;
  for (const record of records) {
    frame[offset++] = record.kind;
    frame[offset++] = record.type.length;
    frame.set(record.type, offset);
    offset += record.type.length;
    view.setUint32(offset, record.payload.length);
    offset += 4;
    frame.set(record.payload, offset);
    offset += record.payload.length;
  }
  return frame;
}

/** Encode the application-level HPS frame. Integer fields use network byte order. */
export function encodeHpsEnvelopes(envelopes: HpsEnvelope | readonly HpsEnvelope[]): Uint8Array {
  return encodeRecords((Array.isArray(envelopes) ? envelopes : [envelopes]).map(encodeRecord));
}

function strictUtf8(bytes: Uint8Array): string {
  const text = bytesToUtf8(bytes);
  const encoded = utf8ToBytes(text);
  if (encoded.length !== bytes.length || encoded.some((value, index) => value !== bytes[index])) {
    throw new TypeError("invalid UTF-8 in HPS envelope");
  }
  return text;
}

/** Return null for a non-envelope body; throw for a malformed envelope frame. */
export function decodeHpsEnvelopes(body: Uint8Array): HpsEnvelope[] | null {
  if (body.length < 2 || body[0] !== 0x48 || body[1] !== 0x45) return null;
  if (body.length < HEADER_BYTES || body[2] !== 1 || body.length > HPS_MAX_BATCH_BYTES) {
    throw new TypeError("invalid HPS envelope frame header");
  }
  const view = new DataView(body.buffer, body.byteOffset, body.byteLength);
  const count = view.getUint16(3);
  const result: HpsEnvelope[] = [];
  let offset = HEADER_BYTES;
  for (let index = 0; index < count; index += 1) {
    if (body.length - offset < RECORD_BYTES) throw new TypeError("truncated HPS envelope record");
    const kind = body[offset++];
    const typeLength = body[offset++];
    if (kind > 1 || body.length - offset < typeLength + 4) {
      throw new TypeError("invalid HPS envelope record");
    }
    const type = strictUtf8(body.subarray(offset, offset + typeLength));
    offset += typeLength;
    const length = view.getUint32(offset);
    offset += 4;
    if (length > body.length - offset) throw new TypeError("truncated HPS envelope payload");
    const payload = body.subarray(offset, offset + length);
    offset += length;
    result.push({ type, value: kind === 0 ? payload.slice() : JSON.parse(strictUtf8(payload)) });
  }
  if (offset !== body.length) throw new TypeError("trailing bytes in HPS envelope frame");
  return result;
}

/** Subscribe without accepting plain messages or failed application handlers. */
export function subscribeHpsEnvelopes(
  node: HpsNode,
  opts: HpsEnvelopeOptions,
  handler: (event: HpsEnvelopeEvent) => void | Promise<void>,
  onError?: (error: unknown, message: HopHpsMessage) => void,
): Subscription {
  const maxInFlight = integer(opts.maxInFlight ?? 64, "maxInFlight", 1, Number.MAX_SAFE_INTEGER);
  const pending = new Set<string>();
  const queue: HopHpsMessage[] = [];
  let active = true;
  let running = false;
  const report = (error: unknown, message: HopHpsMessage) => {
    try { onError?.(error, message); } catch { /* Reporting cannot change delivery. */ }
  };
  const drain = async () => {
    if (running) return;
    running = true;
    try {
      while (active && queue.length) {
        const message = queue.shift()!;
        const id = toBase64(message.id);
        try {
          let records: HpsEnvelope[] | null;
          try {
            records = decodeHpsEnvelopes(message.body);
          } catch (error) {
            report(error, message);
            await node.acceptHpsMessage(message.id);
            continue;
          }
          if (records === null) continue;
          for (let index = 0; index < records.length; index += 1) {
            if (!active) break;
            await handler({ ...records[index], id: message.id, path: message.path, sender: message.sender, index, count: records.length });
          }
          if (active) await node.acceptHpsMessage(message.id);
        } catch (error) {
          report(error, message);
        } finally {
          pending.delete(id);
        }
      }
    } finally {
      running = false;
    }
  };
  const sub = node.onHpsMessage((message) => {
    if (!active || (opts.path !== undefined && message.path !== opts.path)) return;
    if (message.body.length < 2 || message.body[0] !== 0x48 || message.body[1] !== 0x45) return;
    const id = toBase64(message.id);
    if (pending.has(id) || pending.size >= maxInFlight) return;
    pending.add(id);
    queue.push(message);
    void drain();
  });
  return { remove() { active = false; sub.remove(); queue.length = 0; pending.clear(); } };
}

/** A bounded producer: a failed publication stays queued until the caller retries flush. */
export class HpsBatcher {
  private readonly maxBytes: number;
  private readonly maxCount: number;
  private readonly maxDelayMs: number;
  private readonly maxQueued: number;
  private readonly queue: EncodedRecord[] = [];
  private timer: { cancel(): void } | undefined;
  private flushing: Promise<void> | undefined;

  constructor(private readonly node: HpsNode, private readonly path: string, opts: HpsBatchOptions = {}) {
    this.maxBytes = integer(opts.maxBytes ?? HPS_DEFAULT_BATCH_BYTES, "maxBytes", HEADER_BYTES + RECORD_BYTES, HPS_MAX_BATCH_BYTES);
    this.maxCount = integer(opts.maxCount ?? 65535, "maxCount", 1, 65535);
    this.maxDelayMs = integer(opts.maxDelayMs ?? 100, "maxDelayMs", 0, 2147483647);
    this.maxQueued = integer(opts.maxQueued ?? 1024, "maxQueued", 1, Number.MAX_SAFE_INTEGER);
  }

  push(envelope: HpsEnvelope): boolean {
    if (this.queue.length >= this.maxQueued) return false;
    const record = encodeRecord(envelope);
    if (HEADER_BYTES + recordSize(record) > this.maxBytes) throw new RangeError("HPS envelope exceeds the batch byte limit");
    this.queue.push(record);
    if (!this.timer && !this.flushing) {
      const timer = setTimeout(() => { this.timer = undefined; void this.flush().catch(() => {}); }, this.maxDelayMs);
      this.timer = { cancel: () => clearTimeout(timer) };
    }
    return true;
  }

  flush(): Promise<void> {
    if (this.flushing) return this.flushing;
    if (this.timer) { this.timer.cancel(); this.timer = undefined; }
    const run = async () => {
      while (this.queue.length) {
        let size = HEADER_BYTES;
        let count = 0;
        while (count < this.queue.length && count < this.maxCount) {
          const next = recordSize(this.queue[count]);
          if (size + next > this.maxBytes) break;
          size += next;
          count += 1;
        }
        const id = await this.node.hpsPublish(this.path, encodeRecords(this.queue.slice(0, count), this.maxBytes));
        if (id === null) throw new Error("HPS batch publication failed");
        this.queue.splice(0, count);
      }
    };
    this.flushing = run().then(() => {
      this.flushing = undefined;
      if (this.queue.length && !this.timer) {
        const timer = setTimeout(() => { this.timer = undefined; void this.flush().catch(() => {}); }, this.maxDelayMs);
        this.timer = { cancel: () => clearTimeout(timer) };
      }
    }, (error: unknown) => {
      this.flushing = undefined;
      throw error;
    });
    return this.flushing;
  }
}
