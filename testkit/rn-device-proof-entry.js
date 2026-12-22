'use strict';

// Test-only JavaScript entry loaded by Metro into the built React Native demo APK. It runs one Hop
// node, keeps the JavaScript transport seam unused, and logs receiver evidence to the device log.
const pathPrefix = '../apps/react-native/HopDemo/node_modules/';
const React = require(pathPrefix + 'react');
const {AppRegistry, Text, View} = require(pathPrefix + 'react-native');
const {
  Hop,
  bytesToUtf8,
  HOP_BEARERS,
} = require(pathPrefix + '@hop-mesh/react-native');

const APP_SECRET = new Uint8Array(32).fill(0x48);
const DB_PATH = '/data/user/0/com.hopdemo/files/rn-device-bearer-proof.db';
let displayLine = 'starting';

function timestamp() {
  return new Date().toISOString();
}

function log(message) {
  console.log(`${timestamp()} RNPROOF ${message}`);
}

async function startProof() {
  let node;
  try {
    const bearer = global.__RN_PROOF_BEARER__;
    if (!['ble', 'lan', 'lora'].includes(bearer)) {
      throw new Error(`invalid injected bearer ${String(bearer)}`);
    }
    node = await Hop.open({dbPath: DB_PATH, appSecret: APP_SECRET});
    if (node == null) {
      throw new Error(`could not open ${DB_PATH}`);
    }
    node.onMessage(async message => {
      const body = bytesToUtf8(message.body);
      const accepted = await node.acceptInbox(message.id);
      log(`receipt bearer=${bearer} nonce=${body} from=${message.from} accepted=${accepted}`);
      displayLine = `received ${body}`;
    });
    await node.setName(`RN Pixel ${bearer.toUpperCase()} proof`);
    for (const name of HOP_BEARERS) {
      await node.setBearerEnabled(name, name === bearer && name !== 'lora');
    }
    if (bearer === 'lora') {
      const radios = await node.loraRadios(8000);
      const bonded = radios.filter(radio => radio.bonded);
      if (bonded.length !== 1) {
        log(`lora-radios ${JSON.stringify(radios)}`);
        await node.close();
        return;
      }
      await node.setLoraRadio(bonded[0].id);
    }
    await node.publishPrekey();
    await node.start(100);
    const address = await node.address();
    const snapshot = await node.bearerSnapshot();
    displayLine = `${bearer} ${address}`;
    log(`ready bearer=${bearer} self=${address} states=${JSON.stringify(snapshot.states)}`);
    const started = performance.now();
    const reportSnapshot = async () => {
      try {
        const current = await node.bearerSnapshot();
        const elapsedMs = Math.floor(performance.now() - started);
        log(`snapshot bearer=${bearer} elapsedMs=${elapsedMs} states=${JSON.stringify(current.states)}`);
        if (elapsedMs < (bearer === 'lora' ? 660000 : 120000)) setTimeout(reportSnapshot, 2000);
      } catch (error) {
        log(`snapshot-error bearer=${bearer} error=${String(error)}`);
      }
    };
    setTimeout(reportSnapshot, 2000);
  } catch (error) {
    if (node != null) {
      try { await node.close(); } catch (closeError) { log(`close-error error=${String(closeError)}`); }
    }
    displayLine = `fatal ${String(error)}`;
    log(`fatal error=${String(error)}`);
  }
}

function ProofApp() {
  return React.createElement(
    View,
    {style: {flex: 1, padding: 24, backgroundColor: '#ffffff'}},
    React.createElement(Text, {testID: 'rn-proof-state'}, displayLine),
  );
}

log('bundle loaded');
AppRegistry.registerComponent('HopDemo', () => ProofApp);
void startProof();
