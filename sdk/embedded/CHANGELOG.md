# Changelog

Notable changes, generated from [conventional commits](https://www.conventionalcommits.org) by
git-cliff. Do not edit by hand.
## Unreleased

### Features
- serve with `on(service, handler)` by returning the reply, call with `request(contactCode, ...)`, and answer a message with `reply`
- the string destinations of `sendMessage` and `sendServiceRequest` accept a contact code
- the parts desk examples `orders_server` and `orders_client` replace `service_rpc`, which did not compile

### Behaviour changes
- an `onServiceRequest` handler that throws gets three attempts and then the caller gets 500, instead of running on every tick
- a `tick` called from inside a callback sends outgoing frames but delivers nothing

### Bug Fixes
- stop the native bundle tag check from blocking patch-drifted SDKs (9e2428c)
- the examples outgrew the board default partition table (8ad9d65)
- declare Apache-2.0 on the non-core packages (a9c580f)

### CI
- run the security surfaces that were never compiled, and close the ABI guard hole (59392bf)
- bump create-github-app-token to v3.2.0 across all mirrored components (efc9f6c)
- drop unused attestation read access (0137b19)

### Chore
- bump android + embedded to 0.0.4 so both can finally publish (9ceb2e6)
- invert the license tiers, FSL moves from core to services (14d7fec)
- bump android + embedded to 0.0.3 to release the two fixes (4e8924f)

### Documentation
- regenerate from conventional commits (d195880)
- regenerate from conventional commits (9fece1e)
- regenerate from conventional commits (fc4e725)
- regenerate from conventional commits (910695c)
- regenerate from conventional commits (7160289)
- regenerate from conventional commits (3b47a5f)
- regenerate from conventional commits (ffb2acb)
- regenerate from conventional commits (e19ed95)
- regenerate from conventional commits (7a81fb6)
- regenerate from conventional commits (e6b97f2)
- regenerate from conventional commits (2741000)
- regenerate from conventional commits (b96e019)
- regenerate from conventional commits (330c8c6)
- regenerate from conventional commits (096180b)
- regenerate from conventional commits (102ae67)
- regenerate from conventional commits (1572ae2)
- regenerate from conventional commits (a355901)

### Features
- finish inbound (import), drop export_pr (41c095e)
- auto-generate monorepo + per-library changelogs (git-cliff) (8c64c37)
- hop-embedded, the PlatformIO library (ESP32/Arduino/MCU) (4dcd152)

### Other
- bump android and embedded to 0.0.5 for a taggable commit (fb6966a)
- bump embedded and android to 0.0.2, and stop the tagger guessing their version (b655972)
- bind the relay pool in every C-ABI wrapper, and make the ABI guard cover all twelve declarations (PLAT-003, PLAT-004) (ab53d1a)
- label hop-embedded FSL-1.1-ALv2 + restore PlatformIO in bootstrap (b00cf47)

