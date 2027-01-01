# Changelog

Notable changes, generated from [conventional commits](https://www.conventionalcommits.org) by
git-cliff. Do not edit by hand.
## Unreleased

### Bug Fixes
- keep timeout ids 48 h, as long as libhop can admit a reply (f8358aa)
- keep workers alive after Goexit, make a refused reply final, expire timeout ids (95a3a0d)
- update SDK examples for peer identity (d38e5d3)
- remove template disclaimers, document CLA and DCO, and add DCO workflow (2bbcbc6)
- align SDK READMEs and deny.toml with core Apache-2.0 license (84474f5)
- close the round-2 closure-audit reopens (ABI-009, CLAIM-015, CLAIM-016, PROC-002, INFRA-015) (190f4c9)
- handle service request acceptance and add persistent node constructor (ABI-002, ABI-003) (187c46a)
- bundle third-party notices and licenses across packages and targets (ABI-011) (a9ca30f)
- bind C ABI 7 surface and propagate rekey and request errors (ABI-002, ABI-004) (0a5d553)
- format main.go, and drop a rebar3 pin upstream can no longer resolve (137ad19)
- repoint the build identity and published metadata at hopmesh/hop (b2e6203)
- use-after-free-safe teardown across go/python/node (+ elixir safety test) (#134) (42020e3)

### CI
- test every wrapper against the release library (8cabd33)

### Chore
- rotate native artifact signing public key (ABI-008) (cb04197)
- bind the v6 hps surface in the C ABI wrappers the guard enumerates (d33eb3e)
- ignore the hop-install build output (1b89726)
- drop the root license, license per-component (FSL-1.1-ALv2) (#146) (570c680)

### Documentation
- regenerate from conventional commits (9964e9c)
- regenerate from conventional commits (2eea8b7)
- regenerate from conventional commits (6d434fc)
- regenerate from conventional commits (9a7b43c)
- regenerate from conventional commits (d42d84f)
- regenerate from conventional commits (c13f54d)
- regenerate from conventional commits (fab215f)
- regenerate from conventional commits (b5d1bf0)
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
- add Handle, TimeoutError and handlers that run off the pump (a21a715)
- mirror sdk/iyi as hop-sdk-iyi and check it on release (b468d79)
- expose identity in WASM and remaining SDKs (a28180b)
- expose contact identity in SDK wrappers (52a29ab)
- publish verified mirror releases from main (d20b4ac)
- add endpoint acceptance runner (0ad10ef)
- run this repository's own CI, and repoint every canonical-repo gate at hopmesh/hop (d6f9618)
- expose the endpoint CP quorum setter in all six SDKs (#161) (3ce3c0c)
- cluster bindings across all six SDKs (+ passphrase ABI entry) (#154) (865a687)
- example parity + in-process dev certs across go/python/node/elixir (#133) (dae0895)
- reachable-by-name over WSS + /.well-known/hop discovery (#128) (f0a4d27)
- self-certifying reachability records (core + ABI) for DNS-free endpoint discovery (#126) (ef8accd)
- Go endpoint SDK via cgo (net/http-shaped, proven) (#124) (b8b7554)

### Other
- one consistent endpoint surface across node/python/go/elixir (#125) (b6f9884)

### Testing
- learn the server by contact code in the acceptance run (0fb39c8)
- exclude the forgery tests from the wire source manifest (ec1bc84)

