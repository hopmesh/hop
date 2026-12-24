import type {HopNode} from '@hop-mesh/react-native';
import {connectRelay, RelayLink, RelayStateListener} from './relayBearer';

export interface KeptRelay {
  close(): Promise<void>;
}

/** Keep one relay link on the node until the app closes it. */
export function keepRelay(node: HopNode, url: string, onState: RelayStateListener): KeptRelay {
  let closed = false;
  let link: RelayLink | null = null;
  let timer: ReturnType<typeof setTimeout> | null = null;
  let attempt: Promise<void> = Promise.resolve();
  let closePromise: Promise<void> | null = null;
  let delay = 1000;

  function schedule(): void {
    if (closed) {
      return;
    }
    const wait = delay + Math.floor(Math.random() * 1001);
    delay = Math.min(delay * 2, 30_000);
    timer = setTimeout(() => {
      timer = null;
      start();
    }, wait);
  }

  function start(): void {
    attempt = (async () => {
      if (closed) {
        return;
      }
      onState('connecting');
      let upAt: number | null = null;
      let downAt: number | null = null;
      let sawDown = false;
      let signalDown!: () => void;
      const down = new Promise<void>(resolve => {
        signalDown = resolve;
      });
      try {
        const connected = await connectRelay(node, url, (state, detail) => {
          if (state === 'up') {
            upAt = Date.now();
          } else if (state === 'down') {
            downAt = Date.now();
            sawDown = true;
            signalDown();
          }
          if (!closed) {
            onState(state, detail);
          }
        });
        link = connected;
        if (!closed) {
          await down;
        }
        await connected.close();
        link = null;
        if (upAt != null && downAt != null && downAt - upAt >= 20_000) {
          delay = 1000;
        }
      } catch (error) {
        if (!closed && !sawDown) {
          onState('down', String(error));
        }
      }
      schedule();
    })();
  }

  start();
  return {
    close(): Promise<void> {
      if (closePromise != null) {
        return closePromise;
      }
      closed = true;
      if (timer != null) {
        clearTimeout(timer);
        timer = null;
      }
      closePromise = (async () => {
        if (link != null) {
          await link.close();
        }
        await attempt;
      })();
      return closePromise;
    },
  };
}
