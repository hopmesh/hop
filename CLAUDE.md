# Hop monorepo

Hop is a delay-tolerant, untraceable-by-default mesh messenger. The protocol is Rust (`hop-core`),
compiled to a C ABI (`sdk/hop.h`) that every platform binds. This file is the map; each subtree has its
own `CLAUDE.md` with local detail (the nearest one to the files you are editing wins on specifics).

## Layout

```
core/       Rust: the protocol (hop-core), the C ABI crate (hop), the browser build (hop-wasm), stores
services/   Rust daemons: hop-relayd (the relay), hop-endpoint, hop-gateway, hop-telemetryd.
            (Non-mesh services hop-accountd and hop-billingd live in hopmesh/platform; see docs/repo-catalog.md)
sdk/        the C-ABI language wrappers (Kotlin via JNA, Swift) + the xcframework packaging
bearers/    per-platform transport packages (apple/, android/): BLE, LAN, relay
drivers/    per-platform app-facing client (apple/HopDriver, android/hop-driver): node + bearers + UI glue
apps/       every app: apps/apple/HopDemo, apps/android/HopDemo, apps/web/site, apps/ble-lab, apps/esp32
sim/        the WASM swarm sim + scenario checks (real hop-core compiled to wasm); its own subsystem
tools/      CI guards (each with a .test.sh) + build/link helpers + the platform SDK-artifact builders
            (build-xcframework.sh for Apple, build-aar.sh for Android, smoke-test.sh)
docs/       the developer docs site content; docs/audits/ holds the audit-report history
assets/     cross-platform design-asset SOURCE (Font Awesome SVGs), hand-derived into per-platform icons
learn/      standalone site pages, synced into apps/web/site/public/learn at build (like sim/)
```

The organizing axis is **purpose / platform / package-or-app** (the domain is always the root, never
the platform). Platform-specific purposes nest `apple`/`android`/`web`/`esp32` inside:
`bearers/apple/HopBearerBle`, `drivers/android/hop-driver`, `apps/web/site`, `sdk/apple`. There are NO
top-level platform trees. Two level-collapses are intentional and consistent: `sdk/<platform>` has
exactly one wrapper per platform so the platform dir *is* the package, and purposes that are inherently
cross-platform (`core/`, `services/`) carry no platform level at all. The one exception to the axis is
`apps/ble-lab` (a single cross-platform experiment; platform lives inside it), documented in
`apps/CLAUDE.md`.

The content dirs (`sim`, `assets`, `learn`) stay top-level ON PURPOSE: `sim` is a real
subsystem (the core compiled to wasm, 24 references), `assets` feeds all three platforms' icons (not
just web), and `learn` follows `sim`'s sync-into-the-site pattern. Folding them into `apps/web/site`
would break the icon pipeline and demote a subsystem, so they are documented here rather than moved.

## The verify loop (run before calling anything done)

- Rust: `cargo test --workspace`, `cargo clippy --workspace --all-targets -- -D warnings`, `cargo fmt --all --check`. Feature runs: relayd `--features firestore`, sqlite `--features sqlcipher`.
- Kotlin/Android: `gradle test` (SDK), the Android JVM unit tests (see `apps/android/CLAUDE.md`).
- Apple: `swift test` per package (bearers, driver, HopDemoKit); the app is build-only in CI.
- Web/sim: `sim/build-wasm.sh` then `sim/check-pkg-fresh.sh`; `node sim/scenario-check.mjs`.
- CI (`.github/workflows/ci.yml`) is the gate: 30 jobs. Most are path-filtered off `changes`, so a job that skips still has to report. The aggregate `CI gate` depends on the other 29 and is the ONE required context on `main` (branch-protected); `tools/check-required-checks.sh` keeps that list honest, and `tools/doc-path-guard.sh` fails CI when this sentence's counts drift from `ci.yml`. Adding a job means updating both the `changes` outputs and `gate.needs`.

## Repo-specific laws

- **Wire format is a contract.** `bundle.rs BUNDLE_VERSION` is the wire version. Any wire-layout change bumps it, and a bump MUST be followed by `sim/build-wasm.sh` + committing `sim/pkg` (a stamp guard reddens CI otherwise). Never change wire bytes as a side effect (a dep bump must produce identical bytes).
- **Deploy authority lives here.** Every production deployment workflow originates in `hopmesh/hop`; the legacy private monorepo is frozen with no Actions or WIF authority pending archive, and `hopmesh/platform` is pinned private source storage only. Public runtime and bootstrap OpenTofu live under `infra/`. Runtime deploy keeps unchanged public images or builds them before checking out the exact platform commit in `infra/private-source.lock`, then labels every Cloud Run service with both source SHAs and reads them back. The relay fleet is ON since 2026-12-22: one hosted relay in `us-central1`, capped at one instance, switched by the `RELAYS_ENABLED` repository variable (`docs/runbooks/relay-enable-disable.md`). The marketing site continues to deploy from `pages.yml` to hopme.sh.
- **A PR opened by a maintainer merges itself.** `.github/workflows/pr-automerge.yml` fires on `pull_request_target: opened`, and arms merge-commit auto-merge with a PAT for any non-draft PR whose author is OWNER/MEMBER or `jwaldrip`/`dependabot[bot]`. `main` requires no approving review, so armed auto-merge plus a green `CI gate` IS the whole path into `main`, with nobody in the loop. **A PR you intend to be REVIEWED rather than merged MUST be opened `--draft`**: the gate's first term is `!draft`, and `ready_for_review` is a trigger, so marking it ready is the deliberate act that arms the merge. This is the repo's existing mechanism, not a new convention (see the `skipped` then `success` run pairs on that workflow). It has already bitten once: PR #71 carried a private business document and was self-merged into the public repo because nothing read the PR for intent. In response, `pr-automerge.yml` runs `.github/scripts/check-pr-automerge-safety.py`, which normalizes the PR title and body (NFKC, casefold, zero-width and punctuation stripping) and refuses to arm auto-merge when a review-intent or hold marker is present ('do not merge', 'dnm', 'wip', 'rfc', 'research', 'hold', 'review only', 'not ready', 'blocked', 'experiment' and their variants) (PROC-002). The body of a PR that Dependabot opened is not inspected, because it is mostly upstream release notes; its title, commit messages and changed files are (hopmesh/hop#523). To keep a Dependabot PR out, put a marker in its title or make it a draft. The workflow runs again on every edit of the title, body or base branch and on every push, and a run that refuses takes the PR back out (auto-merge off, out of the queue). A run for a push never arms: a PR that was refused and then fixed by a push stays unarmed until it is edited, marked ready again, or queued by hand. Furthermore, with `strict: true` branch protection enforced on `main`, auto-merge requires the PR branch to be fully updated with `main` before the `CI gate` passes and the merge lands (INFRA-011). Import PRs never auto-merge by design, see the comments in that file. Corollary: a PR **body and diff are served unauthenticated and permanently** (`refs/pull/N/head` survives close, branch deletion and merge, and the REST API serves both to anyone), so content that must not be published belongs in NEITHER, whatever you intend to do with the PR.
- **Device-to-device user content is always forward-secret** (Double Ratchet). A `PeerMessage` send without a session ratchet is a bug, never a static seal, and bare `PeerMessage` payloads are rejected symmetrically on both the traced and private receive paths (PROTO-007). This scopes to **user messaging content**: addressed RPC (`ServiceRequest`/`ServiceResponse`, `hops://`, `hop.identify`) and the other sealed-not-ratcheted classes (adverts, HNS answers, vaccines, egress) are statically sealed by design, see DESIGN.md §29.
- **No em-dashes or en-dashes anywhere** (code, comments, docs, commits, PRs). `tools/docs-token-guard.sh` enforces it in CI over docs/site copy and the source trees, and `tools/commit-message-guard.sh` enforces it over introduced commit messages, including encoded and lookalike forms. There are NO carve-outs left for hand-written code: the wire-manifest files (`core/hop-core/vectors/wire-source-manifest.txt`) used to be excluded, on a prose promise to clean them at the next wire bump that v12 and v13 both passed without honouring, and that exclusion was retired in the v13 to v14 bump (audit PROC-001). Most of what the source pass still skips is generated or captured output, listed in `src_excludes`, but TWO exclusions are hand-written and worth knowing: the guard and its own self-test (`--exclude='docs-token-guard.sh'`, `--exclude='docs-token-guard.test.sh'`), which have to spell every banned pattern in order to ban it, and `--exclude='*.svg'` in the shared list, which skips the 31 hand-authored icon and wordmark sources under `assets/`. Neither is generated, so neither is self-policing: the guard pair is held ASCII-clean by the `tools/CLAUDE.md` rule plus its own regression net, and an SVG's copy is on review alone.
- **Iteration mode:** pre-prod, single maintainer. A bundle layout change takes two releases: accept the new version while still writing the old one, then write the new version in the next release. A patch release never changes the wire, breaks an SDK's public interface or raises a platform minimum; those changes wait for a minor release. Keep CI green.

## Working with agents

Isolation is active only when explicitly requested and enabled. Do not assume it from the harness or from the session's starting state.
- In OMP, pass `isolated: true` on each mutating `task` agent, and confirm that isolation is enabled for this session before relying on it. Use the default patch handoff.
- In Claude Code, use `isolation: "worktree"` on each mutating agent.
- If isolation is not confirmed, do not start parallel mutators in the shared checkout. Run them sequentially, or give each one its own worktree created from the pinned base SHA named in its packet, and follow the checkpoint rule below.
- Each mutator starts from the literal base SHA in its packet, not from the parent's current HEAD. Never let two mutators write to the same checkout. Read-only fan-out may share a checkout.
Worktree checkpoint rule for worktrees you create: commit changes to a named branch before yielding. Never leave uncommitted changes or detached-HEAD commits without explicit checkpointing. Before tearing down or pruning a worktree, verify `git status --porcelain` is empty and all commits are reachable from a branch or PR. Do not modify locked or user-owned worktrees. `tools/check-worktree-checkpoints.sh` checks worktrees, and it runs in `tools/local-ci-mirror.sh` rather than CI; CI runs its self-test only.
Additive test module rule: when multiple agents add tests to an existing Rust module, never append inline `mod *_tests` blocks to the end of the shared file. Appending blocks to the same EOF location causes git 3-way merge conflicts where bodies interleave across conflict markers. New test modules must use the per-file convention:
```rust
#[cfg(test)]
#[path = "<file>_<lane>_tests.rs"]
mod <lane>_tests;
```
Child modules in external files retain access to all parent private items via `super::*`. Enforced by `tools/test-module-inline-guard.sh`.

Integration content rule: when merging lane branches into an integration branch, never rely on commit identity or `git branch --contains`. Rebased, superseded, or dropped commits can leave lane work silently abandoned (as commit `f6cfd1fa` was on the branch `origin/fix/r3-legal`, relanded days later as PR #139). Verify content presence for every lane branch before declaring integration complete:
```bash
tools/integration-content-guard.sh <integration-tip> <lane-branch>...
```
The guard performs an in-memory 3-way merge via `git merge-tree` and asserts the residual diff against the integration tree is empty.

Never enumerate environment values. For diagnostics, check fixed variable names and emit only `NAME=set` or `NAME=unset`; never print the value. The checked-in OpenCode policy blocks known environment dumps and clears recognized sensitive values before agent shell processes start.
