# Changelog

Notable changes, generated from [conventional commits](https://www.conventionalcommits.org) by
git-cliff. Do not edit by hand.
## Unreleased

### Bug Fixes
- make put_kv_if_absent_critical required on Store trait (6ab0280)
- revoke in-memory cluster claim on handled gossip persistence failure (93a79be)
- use fallible critical KV writes and prevent telemetry replay across restart (STORE-005, SVC-006) (63cbcf0)

### Documentation
- regenerate from conventional commits (d53953e)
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
- phase 3 hold-until-coordinated quorum (CP; never double-process) (#159) (9900a0d)
- phase 2 rendezvous ownership (exactly-once when the owner is up) (#155) (50bd74f)
- self-clustering endpoints (phase 1 dedup) as a hop-endpoint-core layer over the mesh (#153) (76c420c)

### Testing
- reconcile cross-lane test stores with the required put_kv_if_absent_critical and the encrypted field (PROTO-009, ABI-014) (e4e73e3)

