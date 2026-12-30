// A freestanding wasm32 libhop.a must never make a key without real randomness. This links the
// archive into a bare module with Rust's bundled wasm-ld and drives key generation four ways: no
// source, a source that fails, a source that works, and a second source set too late.
//
//   node core/hop/tests/wasm_random.mjs target/wasm32-unknown-unknown/release/libhop.a
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const archive = process.argv[2];
assert(archive, "usage: node wasm_random.mjs <path to the wasm32 libhop.a>");

const rustc = (...args) => execFileSync("rustc", args, { encoding: "utf8" }).trim();
const host = /^host: (.+)$/m.exec(rustc("-vV"))[1];
const lld = join(rustc("--print", "sysroot"), "lib/rustlib", host, "bin/rust-lld");

const scratch = mkdtempSync(join(tmpdir(), "hop-wasm-random-"));
let module;
try {
  const linked = join(scratch, "probe.wasm");
  execFileSync(lld, [
    "-flavor", "wasm", "--no-entry", "-z", "stack-size=1048576",
    "--export=hop_node_new", "--export=hop_node_address", "--export=hop_node_free",
    "--export=libhop_wasm_set_random", "--export-table", "--growable-table",
    archive, "-o", linked,
  ], { stdio: "inherit" });
  module = new WebAssembly.Module(readFileSync(linked));
} finally {
  rmSync(scratch, { recursive: true, force: true });
}
// The host owes the archive nothing but the callback: no wasm-bindgen or WASI import.
assert.deepEqual(WebAssembly.Module.imports(module), []);

// `(module (import "js" "fill" (func (param i32 i32) (result i32))) (export "fill" (func 0)))`,
// which turns a JavaScript function into one that can sit in the module's function table.
const trampoline = new WebAssembly.Module(new Uint8Array([
  0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
  0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f,
  0x02, 0x0b, 0x01, 0x02, 0x6a, 0x73, 0x04, 0x66, 0x69, 0x6c, 0x6c, 0x00, 0x00,
  0x07, 0x08, 0x01, 0x04, 0x66, 0x69, 0x6c, 0x6c, 0x00, 0x00,
]));

/** A fresh module; `source(bytes)` returns whether it filled them. */
function open(source) {
  const hop = new WebAssembly.Instance(module, {}).exports;
  const table = hop.__indirect_function_table;
  const set = (fill) => {
    const fn = new WebAssembly.Instance(trampoline, {
      js: { fill: (ptr, len) => (fill(new Uint8Array(hop.memory.buffer, ptr >>> 0, len >>> 0)) ? 1 : 0) },
    }).exports.fill;
    const slot = table.grow(1);
    table.set(slot, fn);
    return hop.libhop_wasm_set_random(slot) !== 0;
  };
  if (source) assert.equal(set(source), true, "the first source must be taken");
  return { hop, set };
}

function address({ hop }) {
  const node = hop.hop_node_new();
  assert.notEqual(node, 0, "hop_node_new returned null");
  // A page the module's allocator never hands out: it only uses pages it grew itself.
  const at = hop.memory.grow(1) * 65536;
  assert.notEqual(hop.hop_node_address(node, at), 0);
  const bytes = Buffer.from(new Uint8Array(hop.memory.buffer, at, 32)).toString("hex");
  hop.hop_node_free(node);
  return bytes;
}

const counting = (seed) => {
  let next = seed;
  return (bytes) => {
    for (let i = 0; i < bytes.length; i++) bytes[i] = next = (next * 31 + 7) & 0xff;
    return true;
  };
};

// No source: key generation traps.
assert.throws(() => open(null).hop.hop_node_new(), WebAssembly.RuntimeError);

// A source that fails, whether it wrote nothing or half the buffer: key generation traps, and it
// trapped because of that source.
for (const written of [0, 16]) {
  let asked = 0;
  const failing = open((bytes) => {
    asked++;
    bytes.fill(0x5a, 0, written);
    return false;
  });
  assert.throws(() => failing.hop.hop_node_new(), WebAssembly.RuntimeError);
  assert(asked > 0, "the failing source was never asked");
}

// A working source is the only input to the key: the same bytes give the same address.
const first = address(open(counting(1)));
assert.notEqual(first, "00".repeat(32));
assert.equal(address(open(counting(1))), first);
assert.notEqual(address(open(counting(2))), first);

// The first source wins: a later one is refused and never read.
const taken = open(counting(1));
assert.equal(taken.set(() => assert.fail("the second source was read")), false);
assert.equal(address(taken), first);

console.log("wasm_random: libhop.a makes no key without a working random source");
