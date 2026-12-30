# Changelog

Notable changes, generated from [conventional commits](https://www.conventionalcommits.org) by
git-cliff. Do not edit by hand.
## Unreleased

### Features
- `HopClient.request` calls an hops:// service by contact code, returning a `HopReply` or a `HopTimeoutException` that carries the request id
- `HopClient.reply` answers a message
- `HopEngine` gains `learnContactCode`, `sendRequest` and `pollResponses`, with defaults so existing engines still compile

### Bug Fixes
- `send` after the client has stopped is rejected instead of calling a closed engine
- add the missing import that stopped `examples/ChatApp.kt` from compiling
- publish a javadoc jar, and guard the declared version (9e8123e)
- make HopClient.stop() teardown deterministic (3df729d)
- let AGP 9 coexist with the KMP plugin (98acaa0)

### CI
- correct the sync-back component identity (3972e24)
- SHA-pin the mirror CI actions and exact java-version (09a7208)

### Documentation
- regenerate from conventional commits (d195880)
- regenerate from conventional commits (9fece1e)
- regenerate from conventional commits (fc4e725)
- regenerate from conventional commits (910695c)
- regenerate from conventional commits (7160289)
- regenerate from conventional commits (3b47a5f)
- regenerate from conventional commits (ffb2acb)
- regenerate from conventional commits (e19ed95)

### Features
- wire Copybara mirror, Maven publish, and a CI gate (def84fe)
- mint the Compose Multiplatform client UI SDK (9278580)

### Testing
- run the loop/flow tests on an unconfined dispatcher (7fb1a24)
- make the two coroutine tests deterministic (666b29d)

