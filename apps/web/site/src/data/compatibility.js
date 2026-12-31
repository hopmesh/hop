// Repository-relative evidence is checked by test/compatibility.test.mjs, not imported by the site.
export const tested = { release: 'v0.2.0', bundle: 16, advert: 3 };

export const items = [
  {
    id: 'W1', section: 'Wire compatibility',
    text: 'Each release reads the bundle format of the stable release before it. CI checks the current code against that release\'s committed bundle and device advert vectors.',
    limit: false, evidence: [
      { file: 'core/hop-core/src/wire_overlap_tests.rs', has: 'previous_stable_wire_is_accepted' },
      { file: 'core/hop-core/src/bundle.rs', has: "Each release must accept the previous stable release's wire version." },
    ],
  },
  {
    id: 'W2', section: 'Wire compatibility',
    text: 'A change to the bundle layout takes two releases. The first reads the new version and still writes the old one. The next writes the new version.',
    limit: false, evidence: [{ file: 'core/hop-core/src/bundle.rs', has: 'change takes two releases: accept the new version while still emitting the old one' }],
  },
  {
    id: 'W3', section: 'Wire compatibility',
    text: 'CI runs the current native library against the previous release in both directions over a local TCP link. It sends a message, its acknowledgement, a service request and a channel message.',
    limit: false, evidence: [
      { file: 'core/hop/examples/interop.sh', has: 'for direction, sender, receiver in (("previous_to_head", "previous", "head"),' },
      { file: '.github/workflows/ci.yml', has: 'run: bash core/hop/examples/interop.sh' },
      { file: 'core/hop/examples/interop-previous.json', has: '"legs": {"message": true, "ack": true, "service": true, "channel": true}' },
    ],
  },
  {
    id: 'W4', section: 'Wire compatibility',
    text: 'A build rejects a bundle whose wire version it does not support. It does not try to decode it.',
    limit: false, evidence: [{ file: 'core/hop-core/src/bundle.rs', has: 'Some(&v) if !is_supported_bundle_version(v) =>' }],
  },
  {
    id: 'W5', section: 'Wire compatibility',
    text: `The current code is tested against ${tested.release}, which writes bundle version ${tested.bundle} and advert version ${tested.advert}.`,
    limit: false, evidence: [
      { file: 'core/hop-core/vectors/stable-wire.json', has: '"release": "v0.2.0"' },
      { file: 'core/hop/examples/interop-previous.json', has: '"tag": "v0.2.0"' },
    ],
  },
  {
    id: 'W6', section: 'Wire compatibility',
    text: 'From 0.2.0 a build starts and accepts no new conversation, call or channel with a release older than 0.1.0. A chat that already exists with one continues.',
    limit: true, evidence: [
      { file: 'core/hop-core/src/node_classical_cutoff.rs', has: 'pub(super) fn refuses_classical(' },
      { file: 'docs/release-engineering.md', has: 'From 0.2.0 a build starts and accepts no new classical conversation or call.' },
    ],
  },
  {
    id: 'N1', section: 'Native library and SDKs',
    text: 'The C interface can change in any release.',
    limit: false, evidence: [{ file: 'core/hop-core/src/bundle.rs', has: 'the new version in the following release. The C ABI may change in any release.' }],
  },
  {
    id: 'N2', section: 'Native library and SDKs',
    text: 'The Go, Dart, Swift, Kotlin, Node, Python, Ruby, Crystal and iyi SDKs check the native library\'s ABI version and refuse one that does not match. The Elixir SDK compiles the core into its own native component, so it has nothing to match.',
    limit: false, evidence: [
      { file: 'sdk/go/hop.go', has: 'if got := uint32(C.hop_abi_version()); got != abiExpected {' },
      { file: 'sdk/flutter/lib/src/ffi.dart', has: 'if (got != hopAbiVersion) {' },
      { file: 'sdk/apple/Sources/Hop/Hop.swift', has: 'precondition(hop_abi_version() == HopNode.expectedABIVersion,' },
      { file: 'sdk/android/src/main/kotlin/sh/hopme/Hop.kt', has: 'require(v == HOP_ABI_VERSION)' },
      { file: 'sdk/node/lib/ffi.mjs', has: 'if (got !== ABI_EXPECTED)' },
      { file: 'sdk/python/hop_endpoint/_ffi.py', has: 'if got != _ABI_EXPECTED:' },
      { file: 'sdk/ruby/lib/hop/ffi.rb', has: 'if got != ABI_EXPECTED' },
      { file: 'sdk/crystal/src/hop/ffi.cr', has: 'if got != ABI_EXPECTED' },
      { file: 'sdk/iyi/endpoint.iyi', has: 'if found != ABI_EXPECTED' },
      { file: 'sdk/elixir/native/hop_endpoint/Cargo.toml', has: 'hop = { path = "../../../../core/hop", features = ["sqlcipher"] }' },
    ],
  },
  {
    id: 'N3', section: 'Native library and SDKs',
    text: 'Take the SDK and the native library from the same release. Two releases can share an ABI version and still differ.',
    limit: false, evidence: [
      { file: 'sdk/node/lib/ffi.mjs', has: 'if (got !== ABI_EXPECTED)' },
      { file: 'core/hop-core/src/bundle.rs', has: 'The C ABI may change in any release.' },
    ],
  },
  {
    id: 'N4', section: 'Native library and SDKs',
    text: 'SDK packages share the core\'s major and minor version. Patch numbers can differ. The Go module and the Swift package take their version from the release tag.',
    limit: false, evidence: [{ file: 'tools/version-align-guard.sh', has: 'PATCH may' }],
  },
  {
    id: 'N5', section: 'Native library and SDKs',
    text: 'A patch release does not change the wire format, break an SDK\'s public interface or raise a platform minimum. The release process refuses a patch release that changes the bundle or advert version. The other two promises rest on review, with no tool behind them.',
    limit: false, evidence: [{ file: 'tools/release/publish.py', has: 'def patch_wire_gate(version, sha):' }],
  },
  {
    id: 'S3', section: 'Stored data',
    text: 'A database written by the previous stable release opens in the current build when the app supplies the same identity secret. CI checks that the address is unchanged, a saved session still decrypts, a stored outgoing message is delivered once and no record is dropped. A message still waiting for the other device\'s prekey is outside that check.',
    limit: false, evidence: [
      { file: 'core/hop/examples/store_upgrade.sh', has: 'Store upgrade expectations met' },
      { file: '.github/workflows/ci.yml', has: 'run: bash core/hop/examples/store_upgrade.sh' },
    ],
  },
  {
    id: 'S1', section: 'Stored data',
    text: 'A build refuses a database written with a newer schema than it knows and leaves the file as it was.',
    limit: false, evidence: [
      { file: 'core/stores/hop-store-sqlite/src/lib.rs', has: 'unknown_future_schema_version_refuses_open_and_preserves_state' },
      { file: 'core/hop/src/lib.rs', has: 'future_schema_version_refuses_open_and_preserves_database' },
    ],
  },
  {
    id: 'S2', section: 'Stored data',
    text: 'If a build meets a stored session or queued message it cannot read, it drops that record. The native library logs how many records it dropped at startup, and an app that embeds the core can read the report.',
    limit: false, evidence: [
      { file: 'core/hop-core/src/node.rs', has: 'pub fn take_rehydrate_report(&mut self) -> RehydrateReport {' },
      { file: 'core/hop/src/lib.rs', has: 'hop: rehydrate dropped {} persisted record(s) across an upgrade: {:?}' },
    ],
  },
  {
    id: 'P1', section: 'Message protection',
    text: 'A message between two devices is always encrypted with keys from their own session. If the session cannot start because the other device\'s prekey is not known yet, the message waits. There is no weaker fallback.',
    limit: false, evidence: [{ file: 'core/hop-core/src/node.rs', has: 'Device-to-device content held until we can ratchet it' }],
  },
  {
    id: 'P2', section: 'Message protection',
    text: 'Service requests and channels are encrypted differently. A service request is sealed to the destination\'s long-term key, and channel members share one content key. If one of those keys leaks later, earlier messages can be read.',
    limit: false, evidence: [
      { file: 'DESIGN.md', has: 'Forward secrecy: services are sealed, not ratcheted, by design.' },
      { file: 'DESIGN.md', has: 'content key** shared by members' },
    ],
  },
  {
    id: 'P3', section: 'Message protection',
    text: 'Between two updated devices, keys are agreed with X25519 and ML-KEM-1024 together, so recorded traffic stays closed unless both are broken. Traffic with a device that has not updated uses X25519 alone.',
    limit: false, evidence: [
      { file: 'core/hop-core/src/pq_harvest_tests.rs', has: 'a_hybrid_recording_stays_closed_when_only_x25519_breaks' },
      { file: 'core/hop-core/src/node_link_pq.rs', has: 'Hybrid key exchange inside the link handshake.' },
    ],
  },
  {
    id: 'L6', section: 'Limits', text: 'Addresses and signatures are still Ed25519. The hybrid key agreement does not protect identity.', limit: true, evidence: [] },
  {
    id: 'V1', section: 'Support',
    text: 'Fixes go to the latest release and to main. Older releases are not patched.',
    limit: false, evidence: [{ file: 'SECURITY.md', has: 'the latest tagged release plus the current `main`. Older tags are not patched;' }],
  },
  { id: 'L1', section: 'Limits', text: 'The overlap covers one release. Builds two or more stable releases apart may not talk to each other.', limit: true, evidence: [] },
  { id: 'L2', section: 'Limits', text: 'The overlap is counted in releases, not in time. There is no support window in months.', limit: true, evidence: [] },
  { id: 'L3', section: 'Limits', text: 'Radio links are not covered yet. BLE, local network and LoRa links between builds from different releases are not tested against each other.', limit: true, evidence: [] },
  { id: 'L4', section: 'Limits', text: 'Nothing here promises delivery, delivery time or relay uptime.', limit: true, evidence: [] },
  { id: 'L5', section: 'Limits', text: 'The relay\'s web text, logs and health address can change in any release. Do not build on them.', limit: true, evidence: [] },
];

export const floors = [
  { name: 'Apple', minimum: 'iOS 16, macOS 13', file: 'sdk/apple/Package.swift', has: 'platforms: [.macOS(.v13), .iOS(.v16)]' },
  { name: 'React Native', minimum: 'React Native 0.77.3', file: 'sdk/react-native/package.json', has: '"react-native": ">=0.77.3"' },
  { name: 'React Native for iOS', minimum: 'iOS 16', file: 'sdk/react-native/HopMesh.podspec', has: 's.platforms    = { :ios => "16.0" }' },
  { name: 'React Native for Android', minimum: 'Android API 29', file: 'sdk/react-native/android/build.gradle', has: 'minSdkVersion 29' },
  { name: 'Node', minimum: '18', file: 'sdk/node/package.json', has: '"node": ">=18"' },
  { name: 'Python', minimum: '3.10', file: 'sdk/python/pyproject.toml', has: 'requires-python = ">=3.10"' },
  { name: 'Ruby', minimum: '3.0', file: 'sdk/ruby/hop-endpoint.gemspec', has: 'spec.required_ruby_version = ">= 3.0"' },
  { name: 'Elixir', minimum: '1.15', file: 'sdk/elixir/mix.exs', has: 'elixir: "~> 1.15"' },
  { name: 'Go', minimum: '1.21', file: 'sdk/go/go.mod', has: 'go 1.21' },
  { name: 'Crystal', minimum: '1.15', file: 'sdk/crystal/shard.yml', has: 'crystal: ">= 1.15.0"' },
  { name: 'iyi', minimum: '0.22', file: 'sdk/iyi/README.md', has: 'iyi 0.22.0 or later' },
  { name: 'Dart', minimum: '3.1', file: 'sdk/flutter/pubspec.yaml', has: 'sdk: ^3.1.0' },
];
