#!/usr/bin/env node
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { closeSync, cpSync, existsSync, lstatSync, mkdirSync, mkdtempSync, openSync, readFileSync, readdirSync, readSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, relative, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

export function stageNative(argv = process.argv.slice(2), options = {}) {
if (argv[0] === '--check-archive') {
  if (argv.length !== 2 || argv[1].startsWith('--')) throw new Error('--check-archive requires one archive path');
  const script = join(dirname(fileURLToPath(import.meta.url)), 'check-packed.py');
  execFileSync('python3', [script, resolve(argv[1])], { stdio: 'inherit' });
  return;
}
if (argv.length === 1 && argv[0] === '--prepack') {
  return stageNative(process.env.npm_command === 'publish' ? ['--check', '--release'] : ['--check'], options);
}
const pkg = options.pkg ? resolve(options.pkg) : resolve(dirname(fileURLToPath(import.meta.url)), '..');
const root = options.root ? resolve(options.root) : resolve(pkg, '../..');
const targets = {
  'arm64-v8a': 'aarch64-linux-android',
  'armeabi-v7a': 'armv7-linux-androideabi',
  x86: 'i686-linux-android',
  x86_64: 'x86_64-linux-android',
};
let platform = 'both', bundle, xcframework, jniLibs, check, release = false, sourcesOnly = false;
for (let i = 0; i < argv.length; i++) {
  const arg = argv[i];
  const value = () => {
    const next = argv[++i];
    if (!next || next.startsWith('--')) throw new Error(`${arg} requires a value`);
    return next;
  };
  if (arg === '--platform') platform = value();
  else if (arg === '--bundle') bundle = value();
  else if (arg === '--xcframework') xcframework = value();
  else if (arg === '--jni-libs') jniLibs = value();
  else if (arg === '--sources-only') sourcesOnly = true;
  else if (arg === '--release') release = true;
  else if (arg === '--check') check = argv[i + 1] && !argv[i + 1].startsWith('--') ? resolve(argv[++i]) : pkg;
  else throw new Error(`unknown option ${arg}`);
}
if (!['both', 'ios', 'android'].includes(platform)) throw new Error('invalid platform');
if (release && !check) throw new Error('--release requires --check');
if (bundle && (sourcesOnly || xcframework || jniLibs)) throw new Error('--bundle cannot be combined with other source options');
const sha = () => execFileSync('git', ['rev-parse', 'HEAD'], { cwd: root, encoding: 'utf8' }).trim();
const hashBuffer = Buffer.allocUnsafe(1024 * 1024);
function hash(path) {
  const digest = createHash('sha256');
  const buffer = hashBuffer;
  const fd = openSync(path, 'r');
  try {
    let bytes;
    while ((bytes = readSync(fd, buffer, 0, buffer.length, null)) > 0) digest.update(buffer.subarray(0, bytes));
  } finally { closeSync(fd); }
  return digest.digest('hex');
}
const version = p => JSON.parse(readFileSync(join(p, 'package.json'), 'utf8')).version;
function files(dir) {
  if (!existsSync(dir)) return [];
  const out = [];
  for (const item of readdirSync(dir, { withFileTypes: true })) {
    const path = join(dir, item.name);
    if (item.isSymbolicLink()) throw new Error(`symlink is not allowed: ${path}`);
    if (item.isDirectory()) out.push(...files(path));
    else if (item.isFile()) out.push(path);
    else throw new Error(`unexpected file type: ${path}`);
  }
  return out.sort();
}
function copyFile(source, dest) {
  if (!existsSync(source) || !lstatSync(source).isFile()) throw new Error(`required file missing: ${source}`);
  mkdirSync(dirname(dest), { recursive: true });
  cpSync(source, dest);
}
function copySources(source, dest, suffix) {
  const found = files(source).filter(p => p.endsWith(suffix));
  if (!found.length) throw new Error(`no ${suffix} sources in ${source}`);
  for (const p of found) copyFile(p, join(dest, relative(source, p)));
}
function extract(dir, target, dest) {
  try {
    execFileSync('python3', [join(root, 'tools/native-artifacts.py'), 'extract',
      '--manifest', join(dir, 'native-artifacts.json'), '--signature', join(dir, 'native-artifacts.json.sig'),
      '--public-key', join(root, 'tools/native-artifacts-public.pem'), '--directory', dir,
      '--target', target, '--destination', dest], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
  } catch (error) {
    throw new Error(`native artifact extraction failed: ${error.stderr || error.message}`);
  }
}
function requireFile(p) {
  if (!existsSync(p) || lstatSync(p).isSymbolicLink() || !lstatSync(p).isFile()) throw new Error(`required regular file missing or symlink: ${p}`);
}
function requireDirectory(p) {
  if (!existsSync(p) || lstatSync(p).isSymbolicLink() || !lstatSync(p).isDirectory()) throw new Error(`required directory missing or symlink: ${p}`);
}
function verifySigned(dir, name, entry) {
  const signed = join(dir, name, 'vendor', 'signed-native');
  const manifestPath = join(signed, 'native-artifacts.json');
  const signature = join(signed, 'native-artifacts.json.sig');
  execFileSync('python3', ['-c',
    'import sys; sys.path.insert(0,sys.argv[1]); m=__import__(\"native-artifacts\"); m.verify_signature(sys.argv[2],sys.argv[3],sys.argv[4]); m.load_manifest(sys.argv[2])',
    join(root, 'tools'), manifestPath, signature, join(root, 'tools/native-artifacts-public.pem')], { stdio: 'inherit' });
  const manifest = JSON.parse(readFileSync(manifestPath, 'utf8'));
  if (manifest.source_sha !== entry.sourceSha) throw new Error(`${name} signed source SHA differs`);
  if (manifest.version !== version(dir)) throw new Error(`${name} signed version differs from package`);
  const verifyMember = (target, suffix, path) => {
    const artifact = manifest.artifacts.find(a => a.target === target);
    const matches = artifact?.archive.files.filter(f => f.path === suffix || f.path.endsWith('/' + suffix)) || [];
    if (matches.length !== 1 || hash(path) !== matches[0].sha256) throw new Error(`signed artifact mismatch: ${suffix}`);
  };
  if (name === 'ios') {
    const framework = join(dir, name, 'vendor/libhop.xcframework');
    for (const path of files(framework)) {
      const part = relative(framework, path).split(sep).join('/');
      if (part === 'Info.plist') continue;
      verifyMember('apple-xcframework', `libhop.xcframework/${part}`, path);
    }
    const original = join(signed, 'Info.plist');
    verifyMember('apple-xcframework', 'libhop.xcframework/Info.plist', original);
    execFileSync('python3', ['-c',
      'import plistlib,sys; a=plistlib.load(open(sys.argv[1],"rb")); b=plistlib.load(open(sys.argv[2],"rb")); a["AvailableLibraries"]=[x for x in a["AvailableLibraries"] if x["LibraryIdentifier"] in ("ios-arm64","ios-arm64_x86_64-simulator")]; ids=sorted(x["LibraryIdentifier"] for x in a["AvailableLibraries"]); ids==["ios-arm64","ios-arm64_x86_64-simulator"] and a==b or sys.exit("framework slice metadata differs")',
      original, join(framework, 'Info.plist')]);
    verifyMember('apple-xcframework', 'libhop.xcframework/THIRD-PARTY-NOTICES.md', join(dir, 'THIRD-PARTY-NOTICES.md'));
  } else {
    for (const [abi, target] of Object.entries(targets)) verifyMember(target, 'lib/libhop.so', join(dir, name, 'vendor/jniLibs', abi, 'libhop.so'));
  }
}
function verifySources(dir, name) {
  const mappings = name === 'ios'
    ? [
        ...['Hop', 'HopContract'].map(n => [`sdk/apple/Sources/${n}`, `ios/vendor/Sources/${n}`, '.swift']),
        ...['HopBearerBle', 'HopBearerLan', 'HopBearerMeshtastic'].map(n => [`bearers/apple/${n}/Sources/${n}`, `ios/vendor/Sources/${n}`, '.swift']),
      ]
    : [
        ...['Hop.kt', 'Bearers.kt', 'Requests.kt', 'Transport.kt'].map(n => [`sdk/android/src/main/kotlin/sh/hopme/${n}`, `android/vendor/kotlin/sh/hopme/${n}`, '.kt']),
        ...['ble', 'lan', 'meshtastic'].map(n => [`bearers/android/bearer-${n}/src/main/java/sh/hopme/bearers/${n}`, `android/vendor/kotlin/sh/hopme/bearers/${n}`, '.kt']),
      ];
  const expected = new Set();
  for (const [source, destination, suffix] of mappings) {
    const tree = execFileSync('git', ['ls-tree', '-r', '--name-only', 'HEAD', '--', source], { cwd: root, encoding: 'utf8' }).trim().split('\n').filter(p => p.endsWith(suffix));
    if (!tree.length) throw new Error(`no tracked sources for ${source}`);
    for (const path of tree) {
      const staged = source.endsWith(suffix) ? destination : `${destination}/${path.slice(source.length + 1)}`;
      const content = execFileSync('git', ['show', `HEAD:${path}`], { cwd: root });
      const digest = createHash('sha256').update(content).digest('hex');
      if (!existsSync(join(dir, staged)) || hash(join(dir, staged)) !== digest) throw new Error(`source differs from HEAD: ${staged}`);
      expected.add(staged);
    }
  }
  const sourceRoot = join(dir, name, name === 'ios' ? 'vendor/Sources' : 'vendor/kotlin');
  const actual = files(sourceRoot).map(p => relative(dir, p).split(sep).join('/'));
  if (actual.length !== expected.size || actual.some(p => !expected.has(p))) throw new Error(`${name} staged source inventory differs from HEAD`);
}
function verifyNativeModule(dir, name) {
  const prefix = `sdk/react-native/${name}/`;
  const tracked = execFileSync('git', ['ls-tree', '-r', '--name-only', 'HEAD', '--', prefix], { cwd: root, encoding: 'utf8' })
    .trim().split('\n').filter(Boolean);
  const expected = new Set();
  for (const path of tracked) {
    const staged = `${name}/${path.slice(prefix.length)}`;
    const bytes = execFileSync('git', ['show', `HEAD:${path}`], { cwd: root });
    const digest = createHash('sha256').update(bytes).digest('hex');
    if (!existsSync(join(dir, staged)) || hash(join(dir, staged)) !== digest) throw new Error(`native module differs from HEAD: ${staged}`);
    expected.add(staged);
  }
  const actual = [];
  const base = join(dir, name);
  for (const entry of readdirSync(base, { withFileTypes: true })) {
    if (entry.isDirectory() && ['vendor', 'build', '.gradle', '.hop-maven'].includes(entry.name)) continue;
    const path = join(base, entry.name);
    if (entry.isSymbolicLink()) throw new Error(`symlink is not allowed: ${path}`);
    if (entry.isDirectory()) actual.push(...files(path));
    else if (entry.isFile()) actual.push(path);
    else throw new Error(`unexpected file type: ${path}`);
  }
  const relativeFiles = actual.map(p => relative(dir, p).split(sep).join('/'));
  if (relativeFiles.length !== expected.size || relativeFiles.some(p => !expected.has(p))) throw new Error(`${name} native module inventory differs from HEAD`);
}
function checkTree(dir) {
  requireDirectory(dir);
  requireFile(join(dir, 'vendor.json'));
  for (const name of ['ios', 'android']) {
    requireDirectory(join(dir, name));
    requireDirectory(join(dir, name, 'vendor'));
  }
  const record = JSON.parse(readFileSync(join(dir, 'vendor.json'), 'utf8'));
  if (record.schema !== 1 || record.version !== version(dir)) throw new Error('vendor record schema or version does not match package');
  for (const name of ['ios', 'android']) {
    const entry = record.platforms?.[name];
    if (!entry || !['tree', 'bundle', 'sources-only'].includes(entry.mode)) throw new Error(`${name} staging is missing or invalid`);
    if (entry.mode === 'sources-only') throw new Error(`${name} has sources only and cannot be packed`);
    if (process.env.npm_command === 'publish' && entry.mode !== 'bundle') throw new Error(`${name} was staged from the local tree, not a signed bundle`);
    const mustRelease = release || process.env.npm_command === 'publish';
    if (mustRelease && (entry.mode !== 'bundle' || entry.sourceSha !== sha())) throw new Error(`${name} must use a signed bundle from HEAD`);
    const base = join(dir, name, 'vendor');
    const actual = files(base).map(p => relative(dir, p).split(sep).join('/')).sort();
    const expected = Object.keys(entry.files || {}).sort();
    if (JSON.stringify(actual) !== JSON.stringify(expected)) throw new Error(`${name} vendor inventory differs`);
    const signedFiles = new Set([
      `${name}/vendor/signed-native/native-artifacts.json`,
      `${name}/vendor/signed-native/native-artifacts.json.sig`,
      ...(name === 'ios' ? ['ios/vendor/signed-native/Info.plist'] : []),
    ]);
    for (const path of expected) {
      const allowed = name === 'ios'
        ? path.startsWith('ios/vendor/Sources/') && path.endsWith('.swift')
          || /^ios\/vendor\/libhop\.xcframework\/(?:ios-arm64|ios-arm64_x86_64-simulator)\/(?:libhop\.a|Headers\/(?:hop\.h|module\.modulemap))$/.test(path)
          || /^ios\/vendor\/libhop\.xcframework\/(?:Info\.plist|LICENSE\.md|THIRD-PARTY-NOTICES\.md)$/.test(path)
        : path.startsWith('android/vendor/kotlin/') && path.endsWith('.kt')
          || /^android\/vendor\/jniLibs\/(?:arm64-v8a|armeabi-v7a|x86|x86_64)\/libhop\.so$/.test(path);
      if (!allowed && !(entry.mode === 'bundle' && signedFiles.has(path))) throw new Error(`disallowed vendor file: ${path}`);
      if (hash(join(dir, path)) !== entry.files[path]) throw new Error(`vendor hash differs: ${path}`);
    }
    if (entry.mode === 'bundle') verifySigned(dir, name, entry);
    if (mustRelease) {
      verifySources(dir, name);
      verifyNativeModule(dir, name);
    }
    if (name === 'ios') {
      for (const source of ['Hop/Hop.swift', 'Hop/Runtime.swift', 'HopContract/Bearers.swift', 'HopBearerBle/BleBearer.swift', 'HopBearerLan/LanBearer.swift', 'HopBearerMeshtastic/MeshtasticBearer.swift']) requireFile(join(base, 'Sources', source));
      for (const part of ['ios-arm64', 'ios-arm64_x86_64-simulator']) {
        for (const file of ['libhop.a', 'Headers/hop.h', 'Headers/module.modulemap']) requireFile(join(base, 'libhop.xcframework', part, file));
      }
      for (const file of ['Info.plist', 'LICENSE.md', 'THIRD-PARTY-NOTICES.md']) requireFile(join(base, 'libhop.xcframework', file));
    } else {
      for (const source of ['Hop.kt', 'Bearers.kt', 'Requests.kt', 'Transport.kt', 'bearers/ble/BleBearer.kt', 'bearers/lan/LanBearer.kt', 'bearers/meshtastic/MeshtasticBearer.kt']) requireFile(join(base, 'kotlin/sh/hopme', source));
      for (const abi of Object.keys(targets)) requireFile(join(base, 'jniLibs', abi, 'libhop.so'));
    }
  }
  const notices = join(dir, 'THIRD-PARTY-NOTICES.md');
  requireFile(notices);
  if (record.noticesSha256 !== hash(notices)) throw new Error('root notices hash differs');
  console.error('native staging verified');
}
if (check) {
  checkTree(check);
} else {
  requireDirectory(pkg);
  const recordPath = join(pkg, 'vendor.json');
  if (existsSync(recordPath) || (() => { try { return lstatSync(recordPath).isSymbolicLink(); } catch (error) { if (error.code === 'ENOENT') return false; throw error; } })()) requireFile(recordPath);
  for (const name of (platform === 'both' ? ['ios', 'android'] : [platform])) {
    requireDirectory(join(pkg, name));
    const vendor = join(pkg, name, 'vendor');
    try { if (lstatSync(vendor).isSymbolicLink()) throw new Error(`required directory missing or symlink: ${vendor}`); } catch (error) { if (error.code !== 'ENOENT') throw error; }
  }
  const currentVersion = version(pkg);
  let record = { schema: 1, version: currentVersion, platforms: {} };
  if (existsSync(recordPath)) {
    const previous = JSON.parse(readFileSync(recordPath, 'utf8'));
    if (previous.schema === 1 && previous.version === currentVersion) record = previous;
  }
  const selected = platform === 'both' ? ['ios', 'android'] : [platform];
  const temp = mkdtempSync(join(tmpdir(), 'hop-rn-stage-'));
  try {
    let sourceSha = sha();
    if (bundle) {
      bundle = resolve(bundle);
      // Verify before trusting any field of the signed manifest.
      const first = selected.includes('ios') ? 'apple-xcframework' : targets['arm64-v8a'];
      extract(bundle, first, join(temp, first));
      sourceSha = JSON.parse(readFileSync(join(bundle, 'native-artifacts.json'), 'utf8')).source_sha;
    }
    for (const name of selected) {
      const dest = join(pkg, name, 'vendor');
      rmSync(dest, { recursive: true, force: true });
      mkdirSync(dest, { recursive: true });
      if (bundle) {
        copyFile(join(bundle, 'native-artifacts.json'), join(dest, 'signed-native/native-artifacts.json'));
        copyFile(join(bundle, 'native-artifacts.json.sig'), join(dest, 'signed-native/native-artifacts.json.sig'));
      }
      if (name === 'ios') {
        for (const name of ['Hop', 'HopContract']) copySources(join(root, 'sdk/apple/Sources', name), join(dest, 'Sources', name), '.swift');
        for (const name of ['HopBearerBle', 'HopBearerLan', 'HopBearerMeshtastic']) copySources(join(root, 'bearers/apple', name, 'Sources', name), join(dest, 'Sources', name), '.swift');
        if (!sourcesOnly) {
          const extracted = join(temp, 'apple-xcframework');
          const source = bundle ? join(extracted, 'libhop.xcframework') : resolve(xcframework || join(root, 'sdk/apple/Frameworks/libhop.xcframework'));
          const framework = join(dest, 'libhop.xcframework');
          if (bundle) copyFile(join(source, 'Info.plist'), join(dest, 'signed-native/Info.plist'));
          for (const part of ['ios-arm64', 'ios-arm64_x86_64-simulator']) {
            if (!existsSync(join(source, part))) throw new Error(`missing framework slice ${part}`);
            for (const file of ['libhop.a', 'Headers/hop.h', 'Headers/module.modulemap']) {
              copyFile(join(source, part, file), join(framework, part, file));
            }
          }
          for (const file of ['Info.plist', 'LICENSE.md', 'THIRD-PARTY-NOTICES.md']) copyFile(join(source, file), join(framework, file));
          execFileSync('python3', ['-c', 'import plistlib,sys; p=sys.argv[1]; d=plistlib.load(open(p,"rb")); d["AvailableLibraries"]=[x for x in d["AvailableLibraries"] if x["LibraryIdentifier"] in ("ios-arm64","ios-arm64_x86_64-simulator")]; ids=sorted(x["LibraryIdentifier"] for x in d["AvailableLibraries"]); ids==["ios-arm64","ios-arm64_x86_64-simulator"] or sys.exit("framework must contain each iOS slice exactly once"); plistlib.dump(d,open(p,"wb"),sort_keys=True)', join(framework, 'Info.plist')]);
        }
      } else {
        const kotlin = join(dest, 'kotlin/sh/hopme');
        for (const name of ['Hop.kt', 'Bearers.kt', 'Requests.kt', 'Transport.kt']) copyFile(join(root, 'sdk/android/src/main/kotlin/sh/hopme', name), join(kotlin, name));
        for (const name of ['ble', 'lan', 'meshtastic']) copySources(join(root, `bearers/android/bearer-${name}/src/main/java/sh/hopme/bearers/${name}`), join(kotlin, 'bearers', name), '.kt');
        if (!sourcesOnly) for (const [abi, target] of Object.entries(targets)) {
          let source;
          if (bundle) {
            const extracted = join(temp, target);
            if (!existsSync(extracted)) extract(bundle, target, extracted);
            source = join(extracted, 'lib/libhop.so');
          } else source = join(resolve(jniLibs || join(root, 'apps/android/HopDemo/generated/jniLibs')), abi, 'libhop.so');
          copyFile(source, join(dest, 'jniLibs', abi, 'libhop.so'));
        }
      }
      const hashes = {};
      for (const p of files(dest)) hashes[relative(pkg, p).split(sep).join('/')] = hash(p);
      record.platforms[name] = { mode: sourcesOnly ? 'sources-only' : bundle ? 'bundle' : 'tree', sourceSha, files: hashes };
    }
    if (bundle && selected.includes('ios')) {
      copyFile(join(pkg, 'ios/vendor/libhop.xcframework/THIRD-PARTY-NOTICES.md'), join(pkg, 'THIRD-PARTY-NOTICES.md'));
    } else if (!existsSync(join(pkg, 'THIRD-PARTY-NOTICES.md')) || selected.includes('ios')) {
      copyFile(join(root, 'THIRD-PARTY-NOTICES.md'), join(pkg, 'THIRD-PARTY-NOTICES.md'));
    }
    record.noticesSha256 = hash(join(pkg, 'THIRD-PARTY-NOTICES.md'));
    writeFileSync(recordPath, `${JSON.stringify(record, null, 2)}\n`);
    console.log(`staged ${selected.join(', ')} native ${sourcesOnly ? 'sources' : 'artifacts'}`);
  } finally { rmSync(temp, { recursive: true, force: true }); }
}
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) stageNative();
