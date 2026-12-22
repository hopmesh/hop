const { test } = require('node:test');
const assert = require('node:assert/strict');
const { createHash } = require('node:crypto');
const { execFileSync } = require('node:child_process');
const { copyFileSync, cpSync, existsSync, mkdtempSync, mkdirSync, readFileSync, writeFileSync, rmSync, symlinkSync } = require('node:fs');
const { tmpdir } = require('node:os');
const { dirname, join, resolve } = require('node:path');
const { pathToFileURL } = require('node:url');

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
const loadStage = () => import(pathToFileURL(script).href).then(m => m.stageNative);
function runStage(args, pkg, root, env = {}) {
  return loadStage().then(stageNative => {
    const previous = process.env.npm_command;
    if (env.npm_command === undefined) delete process.env.npm_command;
    else process.env.npm_command = env.npm_command;
    try { stageNative(args, { pkg, root }); }
    finally {
      if (previous === undefined) delete process.env.npm_command;
      else process.env.npm_command = previous;
    }
  });
}
test('argument and source validation refuses invalid invocations', async () => {
  await assert.rejects(() => runStage(['--bundle']), /--bundle requires a value/);
  await assert.rejects(() => runStage(['--platform', 'web']), /invalid platform/);
  await assert.rejects(() => runStage(['--release']), /--release requires --check/);
  await assert.rejects(() => runStage(['--bundle', '/tmp', '--sources-only']), /cannot be combined/);
  await assert.rejects(() => runStage(['--bogus']), /unknown option/);
});
test('tree staging cannot be published', async () => {
  const dir = fixture();
  try {
    await assert.rejects(() => runStage(['--check', dir], undefined, undefined, { npm_command: 'publish' }), /local tree, not a signed bundle/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
test('a claimed bundle without a signed manifest is rejected', async () => {
  const dir = fixture();
  try {
    const recordPath = join(dir, 'vendor.json');
    const record = JSON.parse(readFileSync(recordPath, 'utf8'));
    record.platforms.ios.mode = 'bundle';
    writeFileSync(recordPath, JSON.stringify(record));
    await assert.rejects(() => runStage(['--check', dir]), /native-artifacts\.json/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
test('an extra library is rejected even if its hash is listed', async () => {
  const dir = fixture();
  try {
    const path = 'android/vendor/jniLibs/x86/extra.so';
    writeFileSync(join(dir, path), 'extra');
    const recordPath = join(dir, 'vendor.json');
    const record = JSON.parse(readFileSync(recordPath, 'utf8'));
    record.platforms.android.files[path] = createHash('sha256').update('extra').digest('hex');
    writeFileSync(recordPath, JSON.stringify(record));
    await assert.rejects(() => runStage(['--check', dir]), /disallowed vendor file/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
test('a missing required file, package version mismatch, and source-only mode are refused', async () => {
  const dir = fixture();
  try {
    const recordPath = join(dir, 'vendor.json');
    const original = JSON.parse(readFileSync(recordPath, 'utf8'));
    const record = JSON.parse(JSON.stringify(original));
    delete record.platforms.android.files['android/vendor/jniLibs/x86/libhop.so'];
    rmSync(join(dir, 'android/vendor/jniLibs/x86/libhop.so'));
    writeFileSync(recordPath, JSON.stringify(record));
    await assert.rejects(() => runStage(['--check', dir]), /required file missing/);
    writeFileSync(join(dir, 'package.json'), JSON.stringify({ version: '0.0.4' }));
    await assert.rejects(() => runStage(['--check', dir]), /schema or version/);
    writeFileSync(join(dir, 'package.json'), JSON.stringify({ version: '0.0.3' }));
    original.platforms.ios.mode = 'sources-only';
    writeFileSync(recordPath, JSON.stringify(original));
    await assert.rejects(() => runStage(['--check', dir]), /sources only/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
test('release staging rejects a source SHA different from HEAD', async () => {
  const dir = fixture();
  try {
    const recordPath = join(dir, 'vendor.json');
    const record = JSON.parse(readFileSync(recordPath, 'utf8'));
    record.platforms.ios.mode = 'bundle';
    writeFileSync(recordPath, JSON.stringify(record));
    await assert.rejects(() => runStage(['--check', dir, '--release']), /signed bundle from HEAD/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
test('bundle extraction fails closed and staged symlinks are refused', async () => {
  const dir = fixture();
  try {
    await assert.rejects(() => runStage(['--bundle', join(dir, 'missing')]));
    symlinkSync(join(dir, 'package.json'), join(dir, 'android/vendor/link'));
    await assert.rejects(() => runStage(['--check', dir]), /symlink is not allowed/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
test('tree staging, restaging cleanup, and signed bundle checks pass', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'hop-stage-source-'));
  const repo = resolve(__dirname, '../../..');
  const pkg = join(dir, 'sdk/react-native');
  try {
    const gitDir = execFileSync('git', ['rev-parse', '--absolute-git-dir'], { cwd: repo, encoding: 'utf8' }).trim();
    writeFileSync(join(dir, '.git'), `gitdir: ${gitDir}\n`);
    for (const path of [
      'sdk/apple/Sources/Hop', 'sdk/apple/Sources/HopContract',
      ...['HopBearerBle', 'HopBearerLan', 'HopBearerMeshtastic'].map(n => `bearers/apple/${n}/Sources/${n}`),
      'sdk/android/src/main/kotlin/sh/hopme',
      ...['ble', 'lan', 'meshtastic'].map(n => `bearers/android/bearer-${n}/src/main/java/sh/hopme/bearers/${n}`),
      'THIRD-PARTY-NOTICES.md', 'sdk/react-native/package.json',
    ]) {
      mkdirSync(dirname(join(dir, path)), { recursive: true });
      cpSync(join(repo, path), join(dir, path), { recursive: true });
    }
    await runStage(['--sources-only'], pkg, dir);
    const stale = join(pkg, 'android/vendor/kotlin/stale.kt');
    writeFileSync(stale, 'stale');
    await runStage(['--platform', 'android', '--sources-only'], pkg, dir);
    assert.equal(existsSync(stale), false);

    const xcf = join(dir, 'tree-xcf');
    const plist = '<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>AvailableLibraries</key><array><dict><key>LibraryIdentifier</key><string>ios-arm64</string></dict><dict><key>LibraryIdentifier</key><string>ios-arm64_x86_64-simulator</string></dict><dict><key>LibraryIdentifier</key><string>macos-arm64_x86_64</string></dict></array></dict></plist>';
    for (const slice of ['ios-arm64', 'ios-arm64_x86_64-simulator', 'macos-arm64_x86_64']) {
      mkdirSync(join(xcf, slice, 'Headers'), { recursive: true });
      writeFileSync(join(xcf, slice, 'libhop.a'), slice);
      writeFileSync(join(xcf, slice, 'Headers/hop.h'), '#define HOP_ABI_VERSION 7\n');
      writeFileSync(join(xcf, slice, 'Headers/module.modulemap'), 'module CHop {}\n');
    }
    writeFileSync(join(xcf, 'Info.plist'), plist);
    writeFileSync(join(xcf, 'LICENSE.md'), 'Apache-2.0\n');
    writeFileSync(join(xcf, 'THIRD-PARTY-NOTICES.md'), readFileSync(join(repo, 'THIRD-PARTY-NOTICES.md')));

    const jni = join(dir, 'tree-jni');
    for (const abi of ['arm64-v8a', 'armeabi-v7a', 'x86', 'x86_64']) {
      mkdirSync(join(jni, abi), { recursive: true });
      writeFileSync(join(jni, abi, 'libhop.so'), abi);
    }
    await runStage(['--xcframework', xcf, '--jni-libs', jni], pkg, dir);
    await runStage(['--check', pkg], pkg, dir);
    assert.equal(existsSync(join(pkg, 'ios/vendor/libhop.xcframework/macos-arm64_x86_64')), false);

    const tool = join(dir, 'tools/native-artifacts.py');
    mkdirSync(dirname(tool), { recursive: true });
    copyFileSync(join(repo, 'tools/native-artifacts.py'), tool);
    const key = join(dir, 'test-signing-key.pem');
    const pub = join(dir, 'tools/native-artifacts-public.pem');
    execFileSync('openssl', ['genpkey', '-algorithm', 'EC', '-pkeyopt', 'ec_paramgen_curve:P-256', '-out', key]);
    execFileSync('openssl', ['pkey', '-in', key, '-pubout', '-out', pub]);
    const bundle = join(dir, 'bundle');
    const apple = join(dir, 'archive-apple');
    const android = join(dir, 'archive-android');
    mkdirSync(bundle);
    mkdirSync(apple);
    mkdirSync(join(android, 'lib'), { recursive: true });
    cpSync(xcf, join(apple, 'libhop.xcframework'), { recursive: true });
    writeFileSync(join(android, 'lib/libhop.so'), 'synthetic native library');
    const python = args => execFileSync('python3', [tool, ...args]);
    const appleArchive = join(bundle, 'libhop.xcframework.zip');
    const baseArchive = join(dir, 'base.tar.gz');
    python(['pack', '--root', apple, '--path', 'libhop.xcframework', '--format', 'zip', '--output', appleArchive]);
    python(['pack', '--root', android, '--path', 'lib', '--format', 'tar.gz', '--output', baseArchive]);
    const targets = [
      'x86_64-unknown-linux-gnu', 'aarch64-unknown-linux-gnu', 'aarch64-apple-darwin', 'x86_64-apple-darwin',
      'aarch64-linux-android', 'armv7-linux-androideabi', 'i686-linux-android', 'x86_64-linux-android',
      'xtensa-esp32-espidf', 'xtensa-esp32s2-espidf', 'xtensa-esp32s3-espidf',
      'riscv32imc-esp-espidf', 'riscv32imac-esp-espidf',
    ];
    const artifacts = ['--artifact', `apple-xcframework=${appleArchive}`];
    for (const target of targets) {
      const path = join(bundle, `libhop-${target}.tar.gz`);
      copyFileSync(baseArchive, path);
      artifacts.push('--artifact', `${target}=${path}`);
    }
    const head = execFileSync('git', ['rev-parse', 'HEAD'], { cwd: repo, encoding: 'utf8' }).trim();
    const version = JSON.parse(readFileSync(join(pkg, 'package.json'), 'utf8')).version;
    const manifest = join(bundle, 'native-artifacts.json');
    python(['create', '--output', manifest, '--version', version, '--tag', `v${version}`,
      '--source-sha', head, '--run-id', '1', '--run-attempt', '1', ...artifacts]);
    execFileSync('openssl', ['dgst', '-sha256', '-sign', key, '-out', `${manifest}.sig`, manifest]);
    const tracked = execFileSync('git', ['ls-tree', '-r', '--name-only', 'HEAD', '--',
      'sdk/react-native/ios/', 'sdk/react-native/android/'], { cwd: repo, encoding: 'utf8' }).trim().split('\n').filter(Boolean);
    for (const path of tracked) {
      const destination = join(dir, path);
      mkdirSync(dirname(destination), { recursive: true });
      writeFileSync(destination, execFileSync('git', ['show', `HEAD:${path}`], { cwd: repo }));
    }
    await runStage(['--bundle', bundle], pkg, dir);
    await runStage(['--check', pkg, '--release'], pkg, dir);
    const extra = join(pkg, 'android/src/main/extra.so');
    writeFileSync(extra, 'untracked');
    await assert.rejects(() => runStage(['--check', pkg, '--release'], pkg, dir), /native module inventory differs/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
test('unlisted vendor files and modified artifacts are rejected', async () => {
  const dir = fixture();
  try {
    await runStage(['--check', dir]);
    const extra = join(dir, 'android/vendor/extra.so');
    writeFileSync(extra, 'extra');
    await assert.rejects(() => runStage(['--check', dir]), /inventory differs/);
    rmSync(extra);
    writeFileSync(join(dir, 'android/vendor/jniLibs/x86/libhop.so'), 'changed');
    await assert.rejects(() => runStage(['--check', dir]), /hash differs/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
