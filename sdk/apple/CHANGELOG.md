# Changelog

Notable changes, generated from [conventional commits](https://www.conventionalcommits.org) by
git-cliff. Do not edit by hand.
## Unreleased

### Bug Fixes
- do not crash when a bearer calls back while the runtime is released (b171ab9)

### Chore
- pin the v0.2.0 xcframework checksum (6cd7e52)

### Documentation
- regenerate from conventional commits (d53953e)
- regenerate from conventional commits (9964e9c)
## 0.2.0 (2026-12-31)

### Bug Fixes
- let request work before the runtime's first tick (c9f144a)
- update SDK tests for post-quantum identities (8fef2ea)

### Chore
- 0.2.0 (077863a)
- pin the v0.1.0 archive (54b17e1)

### Documentation
- regenerate from conventional commits (2eea8b7)
- regenerate from conventional commits (6d434fc)
- regenerate from conventional commits (9a7b43c)

### Features
- answer requests with on, call them with request, reply to messages (8e9bdb7)
- mirror sdk/iyi as hop-sdk-iyi and check it on release (b468d79)
## 0.1.0 (2026-12-28)

### Chore
- 0.1.0 (eddf69a)
- pin CHop to the published v0.0.7 archive (3aea98f)

### Documentation
- regenerate from conventional commits (d42d84f)

### Features
- expose identity in WASM and remaining SDKs (a28180b)
- expose contact identity in SDK wrappers (52a29ab)
- authenticate relay links with a throwaway identity (f9fe8cd)

### Other
- keep Hop.swift formatting, add only linkUpPrivate (4d3a814)
## 0.0.7 (2026-12-27)

### Chore
- 0.0.7 (068426b)
- pin CHop to the published v0.0.6 archive (f6a5e94)

### Documentation
- regenerate from conventional commits (c13f54d)
- regenerate from conventional commits (fab215f)
- regenerate from conventional commits (b5d1bf0)
## 0.0.6 (2026-12-24)

### Chore
- 0.0.6 (69e1006)
- pin CHop to the published v0.0.5 archive (59cd88c)
- 0.0.5 (75d13b3)
- pin CHop to the published v0.0.4 archive (6c0dc9b)
## 0.0.4 (2026-12-23)

### Bug Fixes
- allow single-module SDK sources (209308b)
- serialize link reconciliation (b9279e9)
- reconcile bearer link liveness (d5b0d74)
- preserve historical package references (fbf5a65)
- remove template disclaimers, document CLA and DCO, and add DCO workflow (2bbcbc6)
- align SDK READMEs and deny.toml with core Apache-2.0 license (84474f5)
- pin CHop to the reproducible v0.0.3 bundle built at 37a620b432a1a1968ec1bbb503c5f1b02ca3083f (ABI-008) (9532aa8)
- stop the ledger retry-buffer tests racing and unclassify the Apple pin comment (REL-010) (82b5bfe)
- make the native libraries reproducible by pinning SOURCE_DATE_EPOCH (REL-009) (18800a7)
- pin CHop to the v0.0.3 bundle built and attested at cd1289256f23354042ba2b1107cb26c5ad53cbaa (ABI-008) (36540e9)
- pin a consistent deployment target for the SQLCipher/OpenSSL native slices (REL-004) (b2935b9)
- wire authentication feedback and enforce preauth deadline across bearers (PLAT-005) (c51d33d)
- generate a canonical ABI manifest and verify wrapper signatures against it (ABI-009) (385096b)
- propagate hpsRekey failure and do not auto-accept service requests (ABI-002, ABI-004) (498b4c7)
- close the pollServiceRequests pointer scope (ABI-002) (a449e3a)
- fail closed on plain builds and build SQLCipher by default for mobile (ABI-001) (db4121c)
- bind C ABI 7 surface and propagate rekey and secret errors (ABI-002, ABI-004, ABI-005) (278bed2)
- gate release diagnostics and component-redact URLs (PLAT-008) (7401411)
- repoint the build identity and published metadata at hopmesh/hop (b2e6203)

### CI
- preserve release build permission boundary (76e94d6)
- pin stoop v0.17.1 (8f8d646)
- name Apple release validation accurately (16f3802)
- wrap additional Rust and SDK checks (bde90a7)

### Chore
- remove retired pod trunk publisher (e3914cb)
- move the Apple pin, the installer and the sim package to 0.0.4 (a57e983)
- bump version to 0.0.3 across workspace and SDKs (ABI-008) (e01ecbb)
- drop the root license, license per-component (FSL-1.1-ALv2) (#146) (570c680)

### Documentation
- regenerate from conventional commits (f47ea8e)
- regenerate from conventional commits (c2df742)
- regenerate from conventional commits (1678044)
- regenerate from conventional commits (22aa130)
- regenerate from conventional commits (82ae13e)
- regenerate from conventional commits (2556370)
- regenerate from conventional commits (c7cec74)
- regenerate from conventional commits (4967d35)
- regenerate from conventional commits (2c50642)
- regenerate from conventional commits (31070a8)
- regenerate from conventional commits (69af8c7)
- regenerate from conventional commits (d660e0e)
- regenerate from conventional commits (264dff1)
- regenerate from conventional commits (36e923d)
- regenerate from conventional commits (3dc4a0d)
- regenerate from conventional commits (a7b5562)
- regenerate from conventional commits (f21cb57)
- regenerate from conventional commits (54f5112)
- regenerate from conventional commits (0d81f08)
- regenerate from conventional commits (b9cbd37)
- regenerate from conventional commits (de9d778)
- regenerate from conventional commits (47a8bf6)
- regenerate from conventional commits (f67300f)
- regenerate from conventional commits (6e7dc77)
- regenerate from conventional commits (a202908)
- update release runbook and references for v0.0.3 (ABI-008) (70378e0)
- document ABI 7 requirement and release runbook in Package.swift (ABI-008) (b4f219a)
- update prose claims and exclude changelog in check-abi-version (ABI-002, ABI-004, ABI-005) (903bc65)
- regenerate from conventional commits (f592a14)
- regenerate from conventional commits (ce99725)
- regenerate from conventional commits (0ba8f06)
- regenerate from conventional commits (288fb51)
- regenerate from conventional commits (f880b09)
- regenerate from conventional commits (adfd838)
- regenerate from conventional commits (9719166)
- regenerate from conventional commits (b185836)
- regenerate from conventional commits (0c6daf4)
- regenerate from conventional commits (8bd2185)
- regenerate from conventional commits (7c9cd96)
- regenerate from conventional commits (c563741)
- regenerate from conventional commits (9b0e086)
- regenerate from conventional commits (85aa20d)
- regenerate from conventional commits (f174097)
- regenerate from conventional commits (b49b07c)
- regenerate from conventional commits (0b7100d)
- regenerate from conventional commits (7eb4bed)

### Features
- publish verified mirror releases from main (d20b4ac)
- give the Swift SDK the hps:// channel surface (894d361)
- ship the Apple SDK as CocoaPods pods, and make the React Native iOS build work (bcb3796)
- run this repository's own CI, and repoint every canonical-repo gate at hopmesh/hop (d6f9618)
- self-certifying reachability records (core + ABI) for DNS-free endpoint discovery (#126) (ef8accd)

### Other
- publish the three pods to CocoaPods trunk (9dd5b93)

### Refactor
- rename Hop package namespace (4ae2937)
- enforce purpose/platform/package (collapse sdk/wrappers, apps/web -> apps/web/site) (#116) (48ec524)

### Testing
- verify secured links past deadline (cca3062)
- cover bearer deadline overrides (be7b4c1)
- add openKeyed encryption and wrong-key failure integration assertions (ABI-001) (7db937c)

