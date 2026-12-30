const { test } = require('node:test');
const assert = require('node:assert/strict');
const { createHash } = require('node:crypto');
const { execFileSync, spawnSync } = require('node:child_process');
const { copyFileSync, cpSync, existsSync, mkdtempSync, mkdirSync, readFileSync, renameSync, writeFileSync, rmSync, symlinkSync, truncateSync } = require('node:fs');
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
      ...['Hop/Hop.swift', 'Hop/Runtime.swift', 'Hop/Services.swift', 'HopContract/Bearers.swift', 'HopBearerBle/BleBearer.swift', 'HopBearerLan/LanBearer.swift', 'HopBearerMeshtastic/MeshtasticBearer.swift'].map(file => `ios/vendor/Sources/${file}`),
    ],
    android: [
      ...['arm64-v8a', 'armeabi-v7a', 'x86', 'x86_64'].map(abi => `android/vendor/jniLibs/${abi}/libhop.so`),
      ...['Hop.kt', 'Bearers.kt', 'Requests.kt', 'Transport.kt', 'bearers/ble/BleBearer.kt', 'bearers/lan/LanBearer.kt', 'bearers/meshtastic/MeshtasticBearer.kt'].map(file => `android/vendor/kotlin/sh/hopme/${file}`),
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
  writeFileSync(join(dir, 'package.json'), JSON.stringify({ name: '@hop-mesh/react-native', version: '0.0.3' }));
  writeFileSync(join(dir, 'THIRD-PARTY-NOTICES.md'), 'notices');
  const noticesSha256 = createHash('sha256').update('notices').digest('hex');
  writeFileSync(join(dir, 'vendor.json'), JSON.stringify({ schema: 1, version: '0.0.3', platforms, noticesSha256 }));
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
test('missing and flag-shaped operands leave the staged tree untouched', async () => {
  const dir = fixture();
  try {
    const before = readFileSync(join(dir, 'vendor.json'), 'utf8');
    for (const flag of ['--bundle', '--xcframework', '--jni-libs']) {
      await assert.rejects(() => runStage([flag], dir), new RegExp(`${flag} requires a value`));
      await assert.rejects(() => runStage([flag, '--sources-only'], dir), new RegExp(`${flag} requires a value`));
    }
    assert.equal(readFileSync(join(dir, 'vendor.json'), 'utf8'), before);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
test('argument and source validation refuses invalid invocations', async () => {
  await assert.rejects(() => runStage(['--platform', 'web']), /invalid platform/);
  await assert.rejects(() => runStage(['--release']), /--release requires --check/);
  await assert.rejects(() => runStage(['--bundle', '/tmp', '--sources-only']), /cannot be combined/);
  await assert.rejects(() => runStage(['--bogus']), /unknown option/);
});
test('npm inventory excludes stale Maven and stray native files', () => {
  const dir = fixture();
  try {
    const packageJson = JSON.parse(readFileSync(resolve(__dirname, '../package.json'), 'utf8'));
    delete packageJson.scripts;
    writeFileSync(join(dir, 'package.json'), JSON.stringify(packageJson));
    for (const path of ['android/.hop-maven/sh/hopme/stale.aar', 'ios/build/stale', 'ios/vendor/libhop.xcframework/ios-arm64/extra.a']) {
      mkdirSync(dirname(join(dir, path)), { recursive: true });
      writeFileSync(join(dir, path), 'stale');
    }
    const result = JSON.parse(execFileSync('npm', ['pack', '--dry-run', '--ignore-scripts', '--json'], { cwd: dir, encoding: 'utf8' }))[0];
    const paths = result.files.map(file => file.path);
    assert.ok(paths.includes('ios/vendor/libhop.xcframework/ios-arm64/libhop.a'));
    assert.ok(paths.includes('android/vendor/jniLibs/x86/libhop.so'));
    assert.ok(!paths.some(path => path.includes('.hop-maven') || path.startsWith('ios/build/') || path.endsWith('/extra.a')));
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
test('packed archive verifies its inventory, hashes, and compressed size', async () => {
  const source = fixture();
  const root = mkdtempSync(join(tmpdir(), 'hop-packed-test-'));
  const pkg = join(root, 'package');
  const check = resolve(__dirname, '../scripts/check-packed.py');
  try {
    cpSync(source, pkg, { recursive: true });
    for (const path of [
      'android/build.gradle', 'android/consumer-rules.pro', 'android/src/main/AndroidManifest.xml',
      'android/src/main/java/sh/hopme/reactnative/HopMeshModule.kt',
      'android/src/main/java/sh/hopme/reactnative/HopMeshPackage.kt', 'ios/HopMesh.swift', 'ios/HopMesh.m',
    ]) {
      mkdirSync(dirname(join(pkg, path)), { recursive: true });
      writeFileSync(join(pkg, path), 'bridge');
    }
    const pack = name => {
      const archive = join(root, name);
      execFileSync('tar', ['-czf', archive, '-C', root, 'package']);
      return archive;
    };
    const good = pack('good.tgz');
    await runStage(['--check-archive', good]);
    const missing = join(pkg, 'android/vendor/jniLibs/x86/libhop.so');
    rmSync(missing);
    let result = spawnSync('python3', [check, pack('missing.tgz')], { encoding: 'utf8' });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /vendor inventory differs/);
    writeFileSync(missing, 'android/vendor/jniLibs/x86/libhop.so');
    const extra = join(pkg, 'android/vendor/jniLibs/x86/extra.so');
    writeFileSync(extra, 'extra');
    result = spawnSync('python3', [check, pack('extra.tgz')], { encoding: 'utf8' });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /vendor inventory differs/);
    rmSync(extra);
    writeFileSync(missing, 'wrong');
    result = spawnSync('python3', [check, pack('wrong.tgz')], { encoding: 'utf8' });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /vendor hash differs/);
    const large = join(root, 'large.tgz');
    writeFileSync(large, '');
    truncateSync(large, 80_000_000);
    result = spawnSync('python3', [check, large], { encoding: 'utf8' });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /smaller than 80000000/);
  } finally { rmSync(source, { recursive: true, force: true }); rmSync(root, { recursive: true, force: true }); }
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
test('a required file removed with its record is refused', async () => {
  const dir = fixture();
  try {
    const path = join(dir, 'vendor.json');
    const record = JSON.parse(readFileSync(path, 'utf8'));
    delete record.platforms.android.files['android/vendor/jniLibs/x86/libhop.so'];
    rmSync(join(dir, 'android/vendor/jniLibs/x86/libhop.so'));
    writeFileSync(path, JSON.stringify(record));
    await assert.rejects(() => runStage(['--check', dir]), /required regular file missing/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
test('a version mismatch is refused', async () => {
  const dir = fixture();
  try {
    writeFileSync(join(dir, 'package.json'), JSON.stringify({ version: '0.0.4' }));
    await assert.rejects(() => runStage(['--check', dir]), /schema or version/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
test('source-only staging is refused at pack time', async () => {
  const dir = fixture();
  try {
    const path = join(dir, 'vendor.json');
    const record = JSON.parse(readFileSync(path, 'utf8'));
    record.platforms.ios.mode = 'sources-only';
    writeFileSync(path, JSON.stringify(record));
    await assert.rejects(() => runStage(['--prepack'], dir), /sources only/);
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
test('platform directories, vendor directories and the manifest cannot be symlinks', async () => {
  for (const path of ['ios', 'android', 'ios/vendor', 'android/vendor', 'vendor.json']) {
    const dir = fixture();
    try {
      const target = join(dir, path);
      const saved = `${target}.real`;
      renameSync(target, saved);
      symlinkSync(saved, target);
      await assert.rejects(() => runStage(['--check', dir]), /symlink/);
      const args = path === 'vendor.json' ? ['--sources-only'] : ['--platform', path.startsWith('ios') ? 'ios' : 'android', '--sources-only'];
      await assert.rejects(() => runStage(args, dir), /symlink/);
    } finally { rmSync(dir, { recursive: true, force: true }); }
  }
});
test('bundle extraction fails closed and staged symlinks are refused', async () => {
  const dir = fixture();
  try {
    await assert.rejects(() => runStage(['--bundle', join(dir, 'missing')]), /signature is missing/);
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
    mkdirSync(join(pkg, 'ios'), { recursive: true });
    mkdirSync(join(pkg, 'android'), { recursive: true });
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
      writeFileSync(join(xcf, slice, 'Headers/hop.h'), '/* synthetic header */\n');
      writeFileSync(join(xcf, slice, 'Headers/module.modulemap'), 'module CHop {}\n');
    }
    writeFileSync(join(xcf, 'ios-arm64/extra.a'), 'unlisted');
    writeFileSync(join(xcf, 'Info.plist'), plist);
    writeFileSync(join(xcf, 'LICENSE.md'), 'Apache-2.0\n');
    writeFileSync(join(xcf, 'THIRD-PARTY-NOTICES.md'), readFileSync(join(repo, 'THIRD-PARTY-NOTICES.md')));

    const jni = join(dir, 'tree-jni');
    for (const abi of ['arm64-v8a', 'armeabi-v7a', 'x86', 'x86_64']) {
      mkdirSync(join(jni, abi), { recursive: true });
      writeFileSync(join(jni, abi, 'libhop.so'), abi);
    }
    writeFileSync(join(xcf, 'Info.plist'), plist.replace('ios-arm64_x86_64-simulator', 'ios-arm64'));
    await assert.rejects(() => runStage(['--xcframework', xcf, '--jni-libs', jni], pkg, dir), /framework must contain each iOS slice exactly once/);
    writeFileSync(join(xcf, 'Info.plist'), plist);
    await runStage(['--xcframework', xcf, '--jni-libs', jni], pkg, dir);
    await runStage(['--check', pkg], pkg, dir);
    assert.equal(existsSync(join(pkg, 'ios/vendor/libhop.xcframework/macos-arm64_x86_64')), false);
    assert.equal(existsSync(join(pkg, 'ios/vendor/libhop.xcframework/ios-arm64/extra.a')), false);
    writeFileSync(join(pkg, 'THIRD-PARTY-NOTICES.md'), 'stale notice');
    await assert.rejects(() => runStage(['--check', pkg], pkg, dir), /root notices hash differs/);
    copyFileSync(join(repo, 'THIRD-PARTY-NOTICES.md'), join(pkg, 'THIRD-PARTY-NOTICES.md'));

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
    rmSync(join(xcf, 'ios-arm64/extra.a'));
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
      'riscv32imc-esp-espidf', 'riscv32imac-esp-espidf', 'wasm32-unknown-unknown',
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
    rmSync(extra);
    writeFileSync(`${manifest}.sig`, 'invalid signature');
    await assert.rejects(() => runStage(['--bundle', bundle], pkg, dir), /manifest signature is invalid/);
    const signed = JSON.parse(readFileSync(manifest, 'utf8'));
    signed.source_sha = head === '0'.repeat(40) ? '1'.repeat(40) : '0'.repeat(40);
    writeFileSync(manifest, JSON.stringify(signed));
    execFileSync('openssl', ['dgst', '-sha256', '-sign', key, '-out', `${manifest}.sig`, manifest]);
    await runStage(['--bundle', bundle], pkg, dir);
    await runStage(['--check', pkg], pkg, dir);
    await assert.rejects(() => runStage(['--prepack'], pkg, dir, { npm_command: 'publish' }), /signed bundle from HEAD/);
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
