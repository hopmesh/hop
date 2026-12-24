import type {HopNode} from '@hop-mesh/react-native';
import {keepRelay} from '../src/relayRedial';
import type {RelayState} from '../src/relayBearer';

class FakeSocket {
  static sockets: FakeSocket[] = [];
  binaryType = '';
  onopen: (() => void) | null = null;
  onclose: ((event: {code?: number}) => void) | null = null;
  onerror: ((event: {message?: string}) => void) | null = null;
  onmessage: ((event: {data: unknown}) => void) | null = null;
  constructor(readonly url: string) { FakeSocket.sockets.push(this); }
  send(): void {}
  close(): void {}
}

class FakeNode {
  active = new Set<number>();
  maxActive = 0;
  ups = 0;
  downGate: Promise<void> | null = null;
  linkUp(link: number): Promise<void> {
    this.ups += 1;
    this.active.add(link);
    this.maxActive = Math.max(this.maxActive, this.active.size);
    return Promise.resolve();
  }
  async linkDown(link: number): Promise<void> {
    if (this.downGate != null) {
      await this.downGate;
    }
    this.active.delete(link);
  }
  bytesReceived(): Promise<void> { return Promise.resolve(); }
  onOutgoing(): {remove(): void} { return {remove() {}}; }
}

const originalSocket = (globalThis as Record<string, unknown>).WebSocket;
let random: jest.SpyInstance;

beforeEach(() => {
  jest.useFakeTimers();
  random = jest.spyOn(Math, 'random').mockReturnValue(0);
  FakeSocket.sockets = [];
  (globalThis as Record<string, unknown>).WebSocket = FakeSocket;
});

afterEach(() => {
  random.mockRestore();
  (globalThis as Record<string, unknown>).WebSocket = originalSocket;
  jest.useRealTimers();
});

async function flush(): Promise<void> {
  for (let i = 0; i < 12; i += 1) {
    await Promise.resolve();
  }
}

function latest(): FakeSocket {
  const socket = FakeSocket.sockets[FakeSocket.sockets.length - 1];
  if (socket == null) { throw new Error('no socket'); }
  return socket;
}

async function open(): Promise<void> {
  latest().onopen?.();
  await flush();
}

async function drop(): Promise<void> {
  latest().onclose?.({code: 1006});
  await flush();
}

async function advance(ms: number): Promise<void> {
  jest.advanceTimersByTime(ms);
  await flush();
}

test('relay close redials and returns to up without user action', async () => {
  const node = new FakeNode();
  const states: RelayState[] = [];
  const relay = keepRelay(node as unknown as HopNode, 'ws://relay.test/', state => states.push(state));
  await open();
  await drop();
  await advance(999);
  expect(FakeSocket.sockets).toHaveLength(1);
  await advance(1);
  expect(FakeSocket.sockets).toHaveLength(2);
  await open();
  expect(states).toEqual(['connecting', 'up', 'down', 'connecting', 'up']);
  expect(node.maxActive).toBe(1);
  await relay.close();
});

test('app close cancels a scheduled redial', async () => {
  const node = new FakeNode();
  const relay = keepRelay(node as unknown as HopNode, 'ws://relay.test/', () => {});
  await open();
  await drop();
  await relay.close();
  await advance(60_000);
  expect(FakeSocket.sockets).toHaveLength(1);
  expect(node.active.size).toBe(0);
});

test('app close during an in-flight dial waits for and closes the link', async () => {
  const node = new FakeNode();
  const relay = keepRelay(node as unknown as HopNode, 'ws://relay.test/', () => {});
  const closed = relay.close();
  await open();
  await closed;
  await advance(60_000);
  expect(FakeSocket.sockets).toHaveLength(1);
  expect(node.active.size).toBe(0);
});

test('failed first dial retries', async () => {
  const node = new FakeNode();
  const states: RelayState[] = [];
  const relay = keepRelay(node as unknown as HopNode, 'ws://relay.test/', state => states.push(state));
  latest().onerror?.({message: 'refused'});
  await flush();
  expect(states).toContain('down');
  await advance(1000);
  await open();
  expect(states[states.length - 1]).toBe('up');
  expect(node.maxActive).toBe(1);
  await relay.close();
});

test('delay doubles to a cap, includes jitter, and resets after 20 seconds up', async () => {
  random.mockReturnValue(0.9999);
  const node = new FakeNode();
  const relay = keepRelay(node as unknown as HopNode, 'ws://relay.test/', () => {});
  const delays = [1000, 2000, 4000, 8000, 16_000, 30_000, 30_000];
  for (const delay of delays) {
    await open();
    await drop();
    const count = FakeSocket.sockets.length;
    await advance(delay + 999);
    expect(FakeSocket.sockets).toHaveLength(count);
    await advance(1);
    expect(FakeSocket.sockets).toHaveLength(count + 1);
  }
  await open();
  await advance(20_000);
  await drop();
  const count = FakeSocket.sockets.length;
  await advance(1999);
  expect(FakeSocket.sockets).toHaveLength(count);
  await advance(1);
  expect(FakeSocket.sockets).toHaveLength(count + 1);
  await open();
  expect(node.maxActive).toBe(1);
  await relay.close();
});

test('no new link comes up while the prior linkDown is pending', async () => {
  const node = new FakeNode();
  let release = (): void => {};
  node.downGate = new Promise<void>(resolve => { release = resolve; });
  const relay = keepRelay(node as unknown as HopNode, 'ws://relay.test/', () => {});
  await open();
  await drop();
  await advance(60_000);
  expect(FakeSocket.sockets).toHaveLength(1);
  expect(node.ups).toBe(1);
  release();
  await flush();
  await advance(1000);
  await open();
  expect(node.ups).toBe(2);
  expect(node.maxActive).toBe(1);
  await relay.close();
});
