"use strict";

// Runs examples/orders.ts as compiled by `npm run build:examples`, with its real import of the
// package pointed at lib/, over a fake native module that carries requests and replies between nodes.

const test = require("node:test");
const assert = require("node:assert/strict");
const Module = require("node:module");
const path = require("node:path");

const { __setHopNativeForTesting } = require("../lib/native.js");

const sdk = path.resolve(__dirname, "../lib/index.js");
const resolve = Module._resolveFilename;
Module._resolveFilename = function (request, ...rest) {
  return request === "@hop-mesh/react-native" ? sdk : resolve.call(this, request, ...rest);
};

const { serveParts, orderParts } = require("../node_modules/.cache/hop-examples/examples/orders.js");

// Two nodes that can reach each other: what one sends shows up as the other's pump event.
function makeMesh() {
  const listeners = new Map();
  const emit = (event, payload) =>
    setImmediate(() => {
      for (const cb of listeners.get(event) ?? []) cb(payload);
    });
  const emitter = {
    addListener(event, cb) {
      const set = listeners.get(event) ?? new Set();
      set.add(cb);
      listeners.set(event, set);
      return { remove: () => set.delete(cb) };
    },
  };
  let nodes = 0;
  let requests = 0;
  const native = {
    createEphemeral: async () => ++nodes,
    startPump: async () => {},
    closeNode: async () => {},
    contactCode: async (handle) => `hop2:node-${handle}`,
    learnContactCode: async (_handle, code) => code.slice("hop2:".length),
    sendServiceRequest: async (handle, to, service, method, args) => {
      const requestId = Buffer.alloc(32, ++requests).toString("base64");
      const node = Number(to.slice("node-".length));
      emit("HopMesh:serviceRequest", { node, from: `node-${handle}`, requestId, service, method, args });
      return requestId;
    },
    sendServiceResponse: async (handle, to, forRequestId, status, body) => {
      const node = Number(to.slice("node-".length));
      emit("HopMesh:serviceResponse", { node, from: `node-${handle}`, forRequestId, status, body });
      return true;
    },
    acceptServiceRequest: async () => false,
    acceptServiceResponse: async () => true,
  };
  return { native, emitter };
}

test("the parts desk example reserves once and refuses what is not there", async (t) => {
  const mesh = makeMesh();
  __setHopNativeForTesting(mesh.native, mesh.emitter);
  const printed = [];
  t.mock.method(console, "log", (...parts) => printed.push(parts.join(" ")));

  const server = await serveParts();
  await orderParts("hop2:node-1");
  await server.close();
  __setHopNativeForTesting(null);

  assert.deepEqual(printed, [
    "contact code: hop2:node-1",
    "201 reserved 2 x belt-a42, 3 left",
    "409 only 3 left",
  ]);
});
