const { test } = require('node:test');
const assert = require('node:assert/strict');
const { createHash } = require('node:crypto');
const { execFileSync, spawnSync } = require('node:child_process');
const { mkdtempSync, mkdirSync, readFileSync, writeFileSync, rmSync } = require('node:fs');
const { tmpdir } = require('node:os');
const { dirname, join, resolve } = require('node:path');

const script = resolve(__dirname, '../scripts/stage-native.mjs');
function fixture() {
  const dir = mkdtempSync(join(tmpdir(), 'hop-stage-test-'));
  const platforms = {};
  const entries = {
    ios: [
      ...['ios-arm64', 'ios-arm64_x86_64-simulator'].flatMap(slice => ['libhop.a', 'Headers/hop.h', 'Headers/module.modulemap'].map(file => `ios/vendor/libhop.xcframework/${slice}/${file}`)),
      ...['Info.plist', 'LICENSE.md', 'THIRD-PARTY-NOTICES.md'].map(file => `ios/vendor/libhop.xcframework/${file}`),
      ...['Hop/Hop.swift', 'Hop/Runtime.swift', 'HopContract/Bearers.swift', 'HopBearerBle/BleBearer.swift', 'HopBearerLan/LanBearer.swift', 'HopBearerMeshtastic/MeshtasticBearer.swift'].map(file => `ios/vendor/Sources/${file}`),
    ],
    android: [
      ...['arm64-v8a', 'armeabi-v7a', 'x86', 'x86_64'].map(abi => `android/vendor/jniLibs/${abi}/libhop.so`),
      ...['Hop.kt', 'Bearers.kt', 'Transport.kt', 'bearers/ble/BleBearer.kt', 'bearers/lan/LanBearer.kt', 'bearers/meshtastic/MeshtasticBearer.kt'].map(file => `android/vendor/kotlin/sh/hopme/${file}`),
    ],
  };
  for (const [name, paths] of Object.entries(entries)) {
    const files = {};
    for (const path of paths) {
      const target = join(dir, path);
      mkdirSync(dirname(target), { recursive: true });
      writeFileSync(target, path);
      files[path] = createHash('sha256').update(path).digest('hex');
    }
    platforms[name] = { mode: 'tree', sourceSha: '0'.repeat(40), files };
  }
  writeFileSync(join(dir, 'package.json'), JSON.stringify({ version: '0.0.3' }));
  writeFileSync(join(dir, 'THIRD-PARTY-NOTICES.md'), 'notices');
  writeFileSync(join(dir, 'vendor.json'), JSON.stringify({ schema: 1, version: '0.0.3', platforms }));
  return dir;
}
test('tree staging cannot be published', () => {
  const dir = fixture();
  try {
    const result = spawnSync(process.execPath, [script, '--check', dir], { env: { ...process.env, npm_command: 'publish' }, encoding: 'utf8' });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /local tree, not a signed bundle/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
test('a claimed bundle without a signed manifest is rejected', () => {
  const dir = fixture();
  try {
    const recordPath = join(dir, 'vendor.json');
    const record = JSON.parse(readFileSync(recordPath, 'utf8'));
    record.platforms.ios.mode = 'bundle';
    writeFileSync(recordPath, JSON.stringify(record));
    const result = spawnSync(process.execPath, [script, '--check', dir], { encoding: 'utf8' });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /native-artifacts\.json/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
test('an extra library is rejected even if its hash is listed', () => {
  const dir = fixture();
  try {
    const path = 'android/vendor/jniLibs/x86/extra.so';
    writeFileSync(join(dir, path), 'extra');
    const recordPath = join(dir, 'vendor.json');
    const record = JSON.parse(readFileSync(recordPath, 'utf8'));
    record.platforms.android.files[path] = createHash('sha256').update('extra').digest('hex');
    writeFileSync(recordPath, JSON.stringify(record));
    const result = spawnSync(process.execPath, [script, '--check', dir], { encoding: 'utf8' });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /disallowed vendor file/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
test('unlisted vendor files and modified artifacts are rejected', () => {
  const dir = fixture();
  try {
    execFileSync(process.execPath, [script, '--check', dir]);
    const extra = join(dir, 'android/vendor/extra.so');
    writeFileSync(extra, 'extra');
    assert.notEqual(spawnSync(process.execPath, [script, '--check', dir]).status, 0);
    rmSync(extra);
    writeFileSync(join(dir, 'android/vendor/jniLibs/x86/libhop.so'), 'changed');
    assert.notEqual(spawnSync(process.execPath, [script, '--check', dir]).status, 0);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
