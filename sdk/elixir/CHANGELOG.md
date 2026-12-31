# Changelog

Notable changes, generated from [conventional commits](https://www.conventionalcommits.org) by
git-cliff. Do not edit by hand.
## Unreleased

### Features
- reply by returning a value: a one-argument handler's result is a 200 (`nil` or `:ok` a 204)
- `request/6` takes a contact code, and it and `reply` encode non-binary values as JSON
- the parts desk example (`examples/orders_server.exs`, `examples/orders_client.exs`) replaces
  `server.exs` and `client.exs`

### Changed behaviour
- `request/6` returns `{:error, {:timeout, request_id}}` instead of exiting the caller; a closed
  endpoint is `{:error, :closed}`, and an unusable destination is `{:error, :invalid_address}` or
  `{:error, :invalid_contact_code}`
- non-binary `args` and reply bodies are sent as JSON, not Erlang external term format
- handlers run in their own process, one per request, so they run concurrently and may call `request/6`
- a failing handler is tried three times, then the caller gets 500 `the handler failed`, instead of the
  handler being rerun on every tick
- a request for an unregistered service gets 404 `no such service` after two seconds, once any handler
  is registered
- a second `reply` to one request returns `false` and sends nothing

### Bug Fixes
- a request to an address whose contact code was never learned returns `{:error, "UnknownIdentity"}`
  at once instead of waiting out the timeout
- the `echo`, `tcp` and `raw_roundtrip` examples learn the server's contact code, so they run again
- per-mirror repository, and retryable release artifacts (bf04449)
- declare Apache-2.0 on the non-core packages (a9c580f)
- use-after-free-safe teardown across go/python/node (+ elixir safety test) (#134) (42a4a2e)

### CI
- bump create-github-app-token to v3.2.0 across all mirrored components (efc9f6c)
- per-repo release workflows (publish on a vX.Y.Z tag) (277cf32)
- gate the six server SDKs (node/python/go/ruby/crystal/elixir) (#136) (128d003)

### Chore
- drop the root license, license per-component (FSL-1.1-ALv2) (#146) (be2a5a7)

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
- branded, marketable READMEs for every sub-repo (9c2a477)
- stop mentioning DNSSEC (no longer part of the design) (179a278)

### Features
- finish inbound (import), drop export_pr (41c095e)
- auto-generate monorepo + per-library changelogs (git-cliff) (8c64c37)
- expose the endpoint CP quorum setter in all six SDKs (#161) (1bc8eef)
- cluster bindings across all six SDKs (+ passphrase ABI entry) (#154) (afb1632)
- example parity + in-process dev certs across go/python/node/elixir (#133) (d58c460)
- reachable-by-name over WSS + discovery (built-in :ssl, no WS deps) (#130) (d04187f)
- Elixir endpoint SDK via a Rustler NIF (Phoenix/Plug-shaped, proven) (#122) (627c4b3)

### Other
- bump our crates in every standalone/vendored Cargo.lock (aad3ff7)
- bump every published component to 0.0.2 (7b1ffab)
- CLA gate on contributions (preserve commercial relicensing of core) (5a9aa7d)
- SECURITY.md per component + enable-security in the bootstrap script (a1492e9)
- copyright holder is Hop Mesh, LLC (7d8c514)
- fill the Apache-2.0 copyright placeholder (2026 Jason Waldrip) (2fb7d1c)
- CHANGE_REQUEST sync-back + document merge/conversation + confidentiality (9e1dec2)

