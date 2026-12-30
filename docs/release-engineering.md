# Release engineering

How Hop versions, tags, and publishes artifacts. Hop is pre-1.0 and ships from
`main`; this document defines the process we follow so a release is repeatable and
an operator can cut one without guessing.

## Version scheme

Two versions travel independently and MUST NOT be conflated:

1. Crate / product version: `[workspace.package] version` in the root `Cargo.toml`.
   Semantic-versioning-shaped, currently `0.0.x` (pre-1.0). Bumping this is a
   product release. All workspace crates inherit it via `version.workspace = true`.
2. Wire / ABI versions: the interop contract, versioned SEPARATELY from the product.
   - `BUNDLE_VERSION` (`core/hop-core/src/bundle.rs`): the bundle wire version.
     A bundle layout change takes two releases: the first accepts the new version
     while still writing the old one, and the next writes the new version. Update
     wire tests deliberately and retain the previous stable release's compatibility.
   - `HOP_ABI_VERSION` (`sdk/hop.h`, currently ABI 8): the C-ABI contract every
     non-Rust client binds. Wrappers assert `hop_abi_version() == HOP_ABI_VERSION`
     at load, so a mismatch fails loudly at app launch.

The two-release rule has one kind of exception: a new form that is sent only to a peer that has
announced it can read it, such as the hybrid post-quantum handshake, advert and payload
(`PQ_WIRE_VERSION`, `core/hop-core/vectors/pq-v1.json`). Old builds never receive it, so `BUNDLE_VERSION` and
`ADVERT_VERSION` stay put. Such a change still ships in a minor release, which the patch gate
below does not check. From 0.2.0 a build starts and accepts no new classical conversation or call. A
chat that already exists with an older peer continues. 0.1.0 must be released and pinned below as
the interop baseline before that refusal reaches `main`, or 0.1.0 would ship it.

Rule: a product-version bump does NOT imply a wire/ABI bump, and vice versa. State
both in the release notes. The [compatibility policy](https://hopme.sh/docs/compatibility/)
describes the tested release, platform minimums, and limits.

A patch release (`X.Y.Z` with `Z` above 0) never changes the wire. Before it tags anything,
`tools/release/publish.py --decide` reads `BUNDLE_VERSION` and `ADVERT_VERSION` from the
release's source commit and compares them with the stable baseline that the same commit records
in `core/hop-core/vectors/stable-wire.json`. If either differs, the release is refused, or
deferred while an older release is still being completed. A wire change ships in a minor
release. Nothing in the repository checks an SDK's public interface or a platform minimum the
same way; those two parts of the patch promise rest on review.

### Keep the ABI version in sync (thirteen copies, all guarded)
`HOP_ABI_VERSION` is hand-duplicated across the contract and every language wrapper,
and they must all agree:

- `core/hop/src/cabi.rs` (`pub const HOP_ABI_VERSION`), the source of truth, generated
  into `core/hop/include/hop.h` and `sdk/hop.h`.
- one compiled-in expectation per wrapper: `sdk/apple/Sources/Hop/Hop.swift`
  (`expectedABIVersion`), `sdk/android/.../Hop.kt`, `sdk/embedded/src/Hop.h`
  (`HOP_EMBEDDED_ABI_VERSION`), `sdk/go/hop.go` (`abiExpected`), `sdk/node/lib/ffi.mjs`,
  `sdk/python/hop_endpoint/_ffi.py`, `sdk/ruby/lib/hop/ffi.rb`,
  `sdk/crystal/src/hop/ffi.cr` (`ABI_EXPECTED`), `sdk/flutter/lib/src/ffi.dart`
  (`hopAbiVersion`).

`tools/codegen/check-abi-version.sh` does not work from that list. It SWEEPS the tree for
ABI-version literals, fails on any that disagrees with `cabi.rs`, fails on any it cannot
classify (so a fourteenth copy is caught the day it lands), fails when a listed site stops
declaring the constant, and fails when a wrapper pinned to the current level does not bind
the `hop_*` calls that level's bump note in `sdk/hop.h` names. It also holds prose that
states an ABI level ("asserts ABI 8") to the constant. It used to check six of twelve, and
that gap is how the v4 -> v5 bump shipped with a release validator still asserting the
retired level (PLAT-004).

An ABI bump therefore updates `cabi.rs`, regenerates the headers, updates every wrapper's
pinned constant, binds any new calls in every wrapper, and corrects the docs that state the
level, all in the same change. Run the guard locally; it names every location.

## Git tag scheme

- Tag each product release `vMAJOR.MINOR.PATCH` (e.g. `v0.0.3`), matching the root
  `Cargo.toml` version exactly.
- Annotated tags only (`git tag -a v0.0.3 -m "..."`), so the tag carries the
  release notes summary and the tagger identity.
- Tags are cut from `main` after CI is green. The tag SHA is the release SHA and is
  what every published artifact is built from.

## CHANGELOG process

- The project keeps a `CHANGELOG.md` at the repo root, newest entry first,
  Keep-a-Changelog-shaped (`Added` / `Changed` / `Fixed` / `Security` sections).
- Every user-visible or security-relevant change adds a line under an `[Unreleased]`
  heading as part of its PR.
- Cutting a release renames `[Unreleased]` to the new `vX.Y.Z` with the date, and
  opens a fresh empty `[Unreleased]`.
- Security fixes go under `Security` and, if they warrant it, a GitHub Security
  Advisory (see `SECURITY.md`).

## Signed-artifact publishing plan

Hop ships a Rust core plus per-platform wrappers and bearers. The publishing plan,
per surface:

### Canonical native provenance

The canonical native workflow (`.github/workflows/native-artifacts.yml`) triggers on `main` pushes
that match the native artifact input path filter (and manual `workflow_dispatch`), building host and
cross-compiled artifacts across Linux, macOS, iOS, Android, ESP-IDF, and freestanding wasm32 without release secrets. Matrix
builds and CI authorization run unconditionally on matching pushes to prevent build regressions from
hiding behind gated credentials (PROC-005). Only after the exact source commit has a successful
canonical CI gate can the `attest` job sign and attest the release bundle: when
`NATIVE_ARTIFACT_SIGNING_KEY` is provisioned in the `release` environment, it loads the key, creates the
complete archive inventory, signs its manifest, and creates a GitHub OIDC SLSA v1 Sigstore bundle over
the manifest, signature, and every native archive. If the signing key is unprovisioned, the `attest` job
skips cleanly with a notice while the matrix build verification succeeds.
The local Sigstore bundle is part of the immutable release artifact and is verified against the exact
canonical workflow, source SHA, ref, run attempt, GitHub-hosted runner, certificate invocation, and
complete 15-target subject set before a mirror publishes (releases up to v0.1.0 predate the wasm32 target and carry 14). GitHub's attestation API is an additional
storage mirror when the repository plan supports it, not the sole copy of provenance.

#### Repository authority and the monorepo archive invariant

`hopmesh/hop` is the sole canonical workflow, build, and deploy authority. The archived
`hopmesh/monorepo` is retained strictly as an immutable historical trust anchor and git reference
archive:

1. **Legacy trust anchors (`v0.0.1` and `v0.0.2`)**: Pre-migration release artifacts and Sigstore
   attestation certificates legitimately name `hopmesh/monorepo`. The installer (`sdk/go/cmd/hop-install/main.go`)
   pins `legacyBuilder` and `legacyRepository` exclusively for those two tags.
2. **Post-migration tags reject legacy builder**: For `v0.0.3` and all subsequent releases, the
   builder and repository must be `hopmesh/hop`. Any manifest or artifact claiming `hopmesh/monorepo`
   as builder for post-v0.0.2 tags is rejected.
3. **Archived repositories remain readable**: GitHub archives remain accessible via Git and the web
   interface (URLs do not 404), but cannot execute workflows or produce release attestations.
4. **Zero executable edges**: No current or future executable edge, build, package manifest
   repository field, workflow dispatch, or source checkout may target `hopmesh/monorepo`.
5. **Enforcement**: Guarded in CI by `tools/archive-readiness-guard.py` (self-tested by
   `tools/archive-readiness-guard.test.sh`).

#### Main-owned release authority

`.github/workflows/release-tags.yml` runs after a successful canonical `main` push completes
native artifacts or component sync. `tools/release/publish.py` authorizes the source CI run,
verifies the signed native bundle, and matches each mirror commit by exported tree content.
It creates the mirror releases and tags, then publishes the canonical Hop release and its tag.
Apple receives a tag-only child commit with its binary URL and checksum updated; the
`apple-pin-guard.py` checks that manifest and asset before publication.

Registry publishers that need native files use the verified artifact from the successful native
workflow run because the tag event can arrive before the draft GitHub release becomes public. The
final consumer check waits for that public release and verifies its signed assets. Native workflow
artifacts are retained for 90 days, which bounds recovery when a journal has not yet sealed its bundle.

React Native ships as a file on the canonical GitHub release, not as an npm package. Hop publishes with
workflow identity only, and npm will not create a package name for a workflow identity. The
`react-native` job in `release.yml` takes the archive packed once from the verified bundle, writes a
GitHub build attestation for it, and attaches it as `hop-mesh-react-native-X.Y.Z.tgz`. The rail makes
the release public with its 17 signed files, and this job adds the eighteenth. It is the only job in
that workflow that can write to the repository, and it never replaces a finished file.

The consumer check requires exactly those 18 files. It checks the React Native attestation against the
tag and its commit, fetches the package from its public address with npm, requires those bytes to equal
the attested file, and installs them. In the installed package it checks the native libraries and
frameworks against the signed manifests the package carries, and the vendored Swift and Kotlin sources
and the native bridge against the files at the tagged commit. It also installs the Crystal mirror at
the release version and links it to the verified native library.

Recover a failed `Release packages` run with "Re-run failed jobs". A rerun uses the workflow from the
tag, so a defect in the workflow or its tools needs a new version. The `react-native` job attests first
and attaches second, so every rerun of it writes an attestation again for the same bytes before it looks
at the release. What a rerun does:

- `authorize-ci` failed because the release was still a draft: it passes once `Release tags` finishes.
- The attestation step failed: nothing was attached. The rerun attests, then attaches.
- The file is already attached with the same digest: after attesting, the job leaves the file as it is
  and passes.
- GitHub never finished an upload: the job deletes that entry and uploads again.
- The digest differs: the job stops. Do not delete or replace the file. Find out what attached it.
  That version cannot finish its consumer check, so it is superseded: ship the correct file in the next
  version.

##### The build half is rehearsed before a tag runs it

Every toolchain pin and build command for a registry package lives in one composite action,
`.github/actions/release-build`. The `build-*` jobs in `release.yml` run it at the tag, and the six
`release-build-*` jobs in `ci.yml` run the same file on every pull request that can affect a package,
followed by the same manifest step. The Dart SDK pin lives in `.github/actions/install-dart`, which
CI's Flutter job and the release workflow's build, publish and verify jobs all use.
The action ends by checking that the release directory holds exactly the files publishing opens, each
with content (`tools/release/registry.py <package> --check-files`), because a build command can exit
0 and write nothing. A rehearsal runs when `full` is set or its own package's filter is: that
includes the two Elixir native manifest templates under `tools/copybara` for Hex, and the two root
notice files for the crates, which the build scripts copy into the archives.
`tools/release/registry-workflow.test.sh` fails if a pin or a build command moves back into either
workflow, if a package loses its rehearsal or runs behind another package's filter, if the file check
or a Dart install is removed or made skippable, or if the PyPI build and publish jobs name different
Python versions. The shell syntax and `if:` guards scan local actions as well as workflows.

This exists because v0.0.4 could not ship to PyPI or pub.dev. `ubuntu-latest` had moved to an image
with no build of the pinned Python, and `dart pub publish --dry-run`, which exits non-zero on a
warning, found a licence file pub does not recognise and a changelog that did not name the version.
Both steps ran for the first time at the tag. A rerun could not help, because a rerun uses the tagged
workflow and the tagged tree, so both packages had to wait for the next version.

##### Registry publisher settings

Every registry job publishes with the workflow's identity and nothing else. Each registry has to name
this identity as a publisher of its package, with these four values:

| Value | Setting |
| --- | --- |
| Owner | `hopmesh` |
| Repository | `hop` |
| Workflow file | `release.yml` |
| Environment | `registry` |

That is one publisher entry each for `@hop-mesh/endpoint` on npm, `hop-endpoint` on PyPI,
`hop-endpoint` on RubyGems, `hop_endpoint` on Hex, and each of the three crates on crates.io. pub.dev
takes the repository `hopmesh/hop`, the tag pattern `v{{version}}` and the environment `registry`
under the package's automated publishing settings.

The four values name the identity. Two registries also ask whether that identity may publish without
a person approving each release, and this workflow publishes directly, so both answers must be yes:

| Registry | Also required |
| --- | --- |
| npm | Under "Allowed actions", allow `npm publish`. `npm stage publish` is always allowed, and an entry made after 3 September 2026 allows nothing else until direct publishing is ticked. A new entry also expires unless it completes a publish within 2 days; an expired entry cannot be edited, so delete it and make it again. See [npm trusted publishing](https://docs.npmjs.com/trusted-publishers/). |
| Hex | Staged publishing off for the package and for its organization. With it on, a release from a workload identity waits for an approval, and the job fails with `Hex staged the release for approval; it is not published`. See [Hex workload identity](https://hex.pm/docs/workload-identity). |

No registry here lets a workflow identity create a public package. npm, pub.dev, Hex and
[crates.io](https://crates.io/docs/trusted-publishing) all need the name to exist before its first
automated publish. This repository never publishes to npm from a workstation, so a package npm does
not have yet ships as a file on the GitHub release instead, as the React Native package does.

A registry that does not recognise the identity refuses the job, and the job log says so in the
registry's own words: the publisher prints the status, the endpoint and the response text for a
refused request, and runs npm at its verbose level, which is the only level where npm reports a
refused publisher. That text is somebody else's and the log is public, so every line of it passes
through one filter (`clean` in `tools/release/registry.py`) that removes anything shaped like a
credential, and every identity assertion is masked where it is fetched. A refusal is a setting to
correct at the registry, then "Re-run failed jobs". Versions already published are skipped. If Hex
staged a release, approve or reject it at Hex and turn staging off before the re-run.

The settings cannot be read by any tool, so a release run is their only test. A rehearsal proves the
package builds; it does not prove a registry will accept it.

Never merge a version bump while the previous version has a mirror tag without a canonical tag and
verified registries. The one exception is a public version that has to be superseded as described above.
An interrupted cut before its first mirror tag can leave a private canonical
release and uploaded assets behind; automatic discovery does not resume it after a later version
reaches main. To remove that unused record, first confirm its tag has not appeared on any mirror,
then identify its release ID and delete that exact release:

```bash
gh api --paginate 'repos/hopmesh/hop/releases?per_page=100' --jq '.[] | select(.draft == true and .tag_name == "vX.Y.Z") | {id, tag_name}'
gh api --method DELETE "repos/hopmesh/hop/releases/$RELEASE_ID"
```

Substitute the actual version in the lookup and set `RELEASE_ID` to the ID it returns. Do not use
this deletion to recover a version whose mirror tag already exists.

#### Cutting a version

The version pull request holds the output of the first two commands below and nothing else. The
third checks it:

```bash
python3 tools/release/set-version.py X.Y.Z
bash sim/build-wasm.sh
bash tools/version-align-guard.sh --exact
```

`set-version.py` writes every release-owned literal: the package manifests and their lock files,
the Copybara preambles, the Apple manifest URL, the Apple README and local installer default,
the crate version in the site quickstart, and a section for the version in
`sdk/flutter/CHANGELOG.md`, which pub.dev's validator requires. `sim/build-wasm.sh` regenerates `sim/pkg`, because the
generated wasm glue is named after the crate version and `sim/check-pkg-fresh.sh` refuses a stale
copy. The exact guard then reads the writer's own inventory, so a literal the writer owns cannot
be left behind.

After the version pull request merges, watch the runtime deploy for that commit finish before doing
anything else. The deploy builds the pinned commercial source against the tree at the new version, and
it is the first place that combination is built. The 0.0.4 change stopped every deploy for hours
because that source required a public crate at one exact patch version; the requirement has since been
removed, and the deploy is still the only check.

The release is cut from the first update of `main` that declares the release version and was built.
`choose_source` in `tools/release/publish.py` walks `main` back through the commits that declare
the version and takes the oldest of them that has a native artifacts run. When the version pull
request lands by itself, that is its merge commit. A later update does not become the source,
whatever the source's own native run did. The 0.0.5 cut ran under an older rule, the newest commit
with a native run, and a merge that touched a native path moved its tag off the version pull
request's commit.

Put the version pull request in the merge queue by itself, with the queue empty. The queue can land
up to five pull requests in one update of `main`, and only the tip of an update is built: the
native artifacts run and the push CI run both belong to the tip. A version pull request that lands
inside such an update has no run of its own, so the release is cut from that update's tip, with
the other pull requests in it.

The version pull request touches paths that `pr-automerge.yml` will not merge without an approved
review, so a maintainer puts it in the queue by hand. The same workflow takes a pull request it
refuses back out of the queue whenever it runs: when the pull request is opened, reopened or marked
ready, on every edit of its title, body or base branch, and on every push to its branch. A run for
a push never arms a pull request; it can only take one out. Those runs are not ordered, and one
started by an earlier event can still finish after a later one. So finish
every edit and every push first, mark it ready, wait until no `PR auto-merge` run for that pull
request is queued or running, then queue it, and do not edit it or push to it while it is queued.
Do not approve the version pull request. The workflow arms an approved one itself when it is marked
ready or edited, and GitHub then queues it when its checks pass, whatever else is in the queue.

A `PR auto-merge` run that fails within seconds with no steps and the note `Branch "main" is not
allowed to deploy to component-sync due to environment protection rules` is not a fault to chase:
GitHub rejects the environment for a run whose head commit was replaced by a force push, or whose
pull request was closed, in the seconds around the run's creation. The push starts its own run for
the new head, and that run does the inspecting (hopmesh/hop#501 has the counts and the first rebases
observed after the change).

After it merges, add nothing to the queue until CI for its commit is running. CI on `main` runs one
commit at a time and holds one waiting run. A push that arrives while a run is waiting replaces it,
and GitHub cancels the replaced run. The native run for a commit ends by requiring one successful
push CI run for that exact commit (`authorize-ci`), so a version commit that lost its CI run cannot
sign a bundle. Once CI is running, a later push cannot cancel it.

If the version commit's CI run was cancelled, rerun it, and do it before that commit's native run
reaches `Authorize successful canonical CI`. That step follows the one push CI run of its commit
and accepts its newest attempt: in the 0.0.5 cut it authorized attempt 2. The rerun takes the
waiting slot, so GitHub cancels the waiting run of any newer commit. Rerun that one once the first
is running. If the native run had already failed at that step, rerun its failed jobs after CI
succeeds: a finished CI run does not start the release, a successful native run does.

If the version commit's native run fails for another reason, rerun its failed jobs. If the run is
green and left no signed bundle, because signing was skipped while its key was missing, restore the
key and rerun the whole run. If the commit cannot build, land the fix, revert the version pull
request, and land it again by itself: the commits that brought the version back are read in place
of the first ones. That works only until the release has written its draft. The draft records the
source, and landing the version again no longer changes what is published.

The checksum in `sdk/apple/Package.swift` does not move in that pull request. It names a published
archive, and the archive for the new version does not exist until the release has run. The rail
writes the tagged Apple manifest from the signed bundle, so the tag is correct without it. After
the release is public, pin the new archive in a second pull request that changes only that
checksum and its provenance comment, and prove it against the live URL:

```bash
python3 tools/apple-pin-guard.py
```

Until that pin lands, the mirror's `main` names the new URL with the previous checksum, so a
consumer that tracks the branch instead of a tag cannot resolve the binary target.

The wire baseline moves after the release is public too, in one more pull request. Three files name
the previous release and they move together:

- `core/hop-core/vectors/stable-wire.json` holds the bundles and adverts of the newest release.
  `previous_stable_wire_is_accepted` decodes and verifies every one with the current code, and a
  patch release is refused when its wire version differs from this file.
- `core/hop/examples/interop-previous.json` names the newest release's native archives. The
  `contract` job runs them against the current tree in both directions.
- `apps/web/site/src/data/compatibility.js` states the tested release and its bundle and advert
  versions on the compatibility page (`tested`, and the two evidence strings that quote the files
  above). `apps/web/site/test/compatibility.test.mjs` fails while it names a different release.

The same job runs `store_upgrade.sh` against the archive named by this baseline. It opens a database
written by that release with the same host-saved identity secret, checks the address, decrypts a
peer message using the saved session, delivers a queued message that the release stored as an
encrypted bundle, and checks for dropped records. It does not cover a message kept back until the
peer's prekey arrives. The store upgrade test moves with `interop-previous.json` when the baseline
changes.

Write the first from the tag. The command copies the release's own committed corpus, cut down to
names and bytes, and keeps the two explanatory fields as they are:

```bash
tag=vX.Y.Z
source=$(git rev-parse "$tag^{commit}")
bundle=$(git show "$tag:core/hop-core/src/bundle.rs" |
  sed -n 's/^pub const BUNDLE_VERSION: u8 = \([0-9]*\);$/\1/p')
advert=$(git show "$tag:core/hop-core/src/discover.rs" |
  sed -n 's/^pub const ADVERT_VERSION: u8 = \([0-9]*\);$/\1/p')
git show "$tag:core/hop-core/vectors/bundle-v$bundle.json" | jq \
  --arg release "$tag" --arg source "$source" --argjson bundle "$bundle" --argjson advert "$advert" \
  --arg provenance "$(jq -r .corpus_provenance core/hop-core/vectors/stable-wire.json)" \
  --arg next "$(jq -r .next_release core/hop-core/vectors/stable-wire.json)" \
  '{release: $release, bundle_version: $bundle, advert_version: $advert, corpus_source: $source,
    corpus_provenance: $provenance, next_release: $next,
    bundles: [.bundles[] | {name, bytes_hex}], adverts: [.adverts[] | {name, bytes_hex}]}' \
  > stable-wire.next.json
mv stable-wire.next.json core/hop-core/vectors/stable-wire.json
```

Run against the tag the committed file names, that command reproduces it byte for byte.

Then set `tag` in `interop-previous.json` to the new tag, and each `sha256` to the digest GitHub
records for the Go mirror's archive of the same name:

```bash
gh release view "$tag" --repo hopmesh/hop-sdk-go --json assets \
  --jq '.assets[] | select(.name | test("^libhop-.*\\.tar\\.gz$")) | [.name, .digest] | @tsv'
```

Prove both before pushing. The second command prints `delivered` for all twelve legs and then
`Interop expectations met`:

```bash
cargo test -p hop-core previous_stable_wire_is_accepted
bash core/hop/examples/interop.sh
bash core/hop/examples/store_upgrade.sh
```

The mirror-side release and `sync-back.yml` workflows are retired. Contributions from mirrors
use the canonical sync workflow's import dispatch path. Mirror branch protection must still
permit the component sync App's fast-forward exports.

### ESP32 prebuilt archives: the download path is RETIRED

`libhop-esp-release.yml` used to build two ESP32 `libhop.a` archives plus `sdk/hop.h` and publish them
as a GitHub Release on a standalone `libhop` repo. That workflow is deleted, and the embedded prebuilt
download is explicitly retired in this same change.

1. **The publishing workflow could not run.** Its publish job minted a token from `HOP_RELEASE_APP_ID`
   / `HOP_RELEASE_APP_PRIVATE_KEY`, and neither name was ever provisioned in the org, the repository,
   or the `release` environment. Creating that App is an org-owner action, so the workflow sat in the
   tree as a documented path that nothing could exercise.
2. **The consumer repo is gone too.** `sdk/embedded`'s `release.yml` used to consume the signed native
   bundle from a standalone `hop-embedded` repo, and `install-libhop.py` pointed at the same place.
   That repo is being deleted and it had ZERO releases, which is why the download is retired outright
   rather than repointed at something else.
3. **The build is unaffected.** `native-artifacts.yml` still builds the embedded targets in tree
   (`xtensa-esp32-espidf`, `xtensa-esp32s2-espidf`, `xtensa-esp32s3-espidf`, `riscv32imc-esp-espidf`,
   `riscv32imac-esp-espidf`) under a signed manifest with a Sigstore bundle. What is retired is the
   standalone repo that redistributed the output, not the ability to produce it.

For the record, because an earlier comment in that workflow claimed the opposite: the path DID publish
once. The retired `libhop` repo's release `v0.0.1` (2026-07-17) carried `hop.h`,
`libhop-esp32-xtensa.a` and `libhop-esp32-riscv.a`, produced by the pre-`4d5344a` version of the
workflow, which used the org `HOP_SYNC_TOKEN` rather than a libhop-only App. Those are the only real
release assets the retired fleet ever held, and they were already documented as unsupported and
superseded. See `docs/repo-catalog.md`.

Restoring an ESP32 download path means deciding where it publishes FIRST, then restoring the workflow
from history and provisioning the App. Do not restore the workflow on its own: with no destination it
recreates the same dead path.

### Secret inventory: what checks that a workflow's credentials exist

`tools/workflow-secrets.json` declares every `secrets.NAME` the workflows read and the ONE scope it is
provisioned in. Three checks hold it to reality, and they answer different questions:

| Check | Runs | Answers |
| --- | --- | --- |
| `python3 tools/workflow-secrets-guard.py` | CI, every push (the `automation` job) | do the workflows and the manifest agree, does every environment-scoped name get read only by a job declaring that environment, and is every declared name covered by a presence job |
| the `secret-presence*` jobs in `branch-protection-audit.yml` | weekly cron plus pushes to `main` | is each declared name ACTUALLY set, asked from inside a job in that scope, with no credential (each name is passed as an is-it-non-empty boolean, never a value) |
| `python3 tools/workflow-secrets-guard.py --verify-live` | by hand, never in a workflow | the same question through the API, across org, repository and environment inventories. It needs `admin:org` plus secrets read, which no provisioned token here has, so no workflow runs it |

The static pass cannot detect a DELETED secret, only a manifest that disagrees with the workflow files.
That is what the presence jobs are for: deleting `BRANCH_PROTECTION_TOKEN` makes them red.

Mirror-side release workflows no longer mint source tokens; the canonical release rail reads
the source through its own workflow token.

### C ABI header (`sdk/hop.h`)

The universal contract. It is generated from `core/hop/src/cabi.rs` via cbindgen
(`core/hop/regen-header.sh`) and CI fails if the committed header drifts. On
release, tag the header state; downstream (ESP32, C++, ObjC) pins to a tag.
Any `HOP_ABI_VERSION` bump is a breaking release for all consumers.

### Apple: xcframework + SwiftPM

- Build the xcframework with `sdk/apple/build-xcframework.sh` (device +
  simulator slices).
- Publish plan: attach the built `.xcframework` (zipped) to the GitHub release for
  the tag, and reference it from `Package.swift` as a `binaryTarget` with the
  release URL and its checksum (`swift package compute-checksum`). The checksum is
  the integrity gate; sign the release artifact and, for a notarized distribution,
  codesign + notarize the framework before zipping.
- The three per-bearer SwiftPM packages (`bearers/apple/HopBearer{Ble,Lan,Relay}`; Multipeer /
  Wi-Fi P2P is an in-driver transport, not an extracted package)
  and the SDK wrapper are pitched as independently publishable. Each already carries its own
  `LICENSE.md` so the Apache-2.0 terms travel with the package (see the license note below).

### CocoaPods podspecs: the mirrors do not publish them (open gap)

`sdk/apple` ships three podspecs (`CHop`, `HopContract`, `HopSDK`) so the React Native SDK can depend on
the Apple SDK the ordinary CocoaPods way. Two facts make them unusable from outside the monorepo today,
and both are verified rather than assumed:

1. **No mirror carries them.** `hopmesh/hop-sdk-apple` has tags `v0.0.1` and `v0.0.2` and a `main`
   branch, and its tree contains ZERO `.podspec` files at any of those refs. An earlier
   `sdk/react-native/README.md` pointed consumers at those tags; every URL 404s.
2. **A raw-URL `:podspec` fetch cannot evaluate them even where the file exists.** Each podspec
   `File.read`s `Package.swift` from its own directory while CocoaPods evaluates it, and `CHop` reads
   `LICENSE.md` as well. A `:podspec =>` URL fetches one file into a temp directory with neither beside
   it, so evaluation dies on the first read (`CHop.podspec` line 19, `Errno::ENOENT`). Pointing at
   `raw.githubusercontent.com/hopmesh/hop/main/sdk/apple/*.podspec` therefore fails at `pod install`
   despite returning 200.

Consumers today must vendor five files side by side from a monorepo checkout (the three podspecs,
`Package.swift`, `LICENSE.md`), which is what `sdk/react-native/README.md` now documents. The real fix
is release engineering, not documentation: the `hop-sdk-apple` mirror's release workflow must publish
the three podspecs **alongside `Package.swift` and `LICENSE.md`** so an external `Podfile` can resolve
them without vendoring. Publishing the podspecs alone would recreate failure 2. Until that lands, do
not "fix" the README back to URLs on the strength of a 200 response.

### Android: AAR + Maven

- Build the Kotlin SDK wrapper AAR from `sdk/android` (Gradle). Bundle the
  `libhop` shared objects for `arm64-v8a`, `armeabi-v7a`, `x86`, and `x86_64`
  into the AAR's `jniLibs`.
- Publish plan: publish to a Maven repository (GitHub Packages or Maven Central)
  under a stable group id, versioned to the release tag. Sign artifacts with the
  Gradle signing plugin (GPG) so consumers can verify. Use the Gradle WRAPPER for
  reproducible builds (the CI currently uses the runner's system gradle; switch to
  `./gradlew` before publishing).

### Rust crates

- Each workspace crate carries its OWN crate-local `LICENSE.md`. Crates under
  `services/` use FSL-1.1-ALv2 (and point at it via `license-file = "LICENSE.md"`
  in their `[package]`, since FSL is not an SPDX id). Crates under `core/` use
  Apache-2.0.
- The three published public crates (`hop-mesh-core`, `hop-mesh-store-sqlite`, and
  `hop-mesh-store-firestore`) are prepared with `tools/crates-publish.py` and published through
  `.github/workflows/release.yml`, mapping the local crate names to their
  crates.io package identities and resolving sibling dependencies to versioned requirements.
## License note (per-component)

There is no repo-wide root license. Each component carries its own `LICENSE.md` so its
terms travel with any package or split repository. Components under `services/` use
FSL-1.1-ALv2; `core/`, SDKs, bearers, drivers, and apps use Apache-2.0. The
`tools/repo-integrity-guard.sh` check enforces the exact text for each tier and rejects
missing, truncated, or cross-tier copies. The Font Awesome asset license remains
separate from these code licenses.

## Dependency resolution and lowest-supported-bound policy (INFRA-013)

Hop ships client endpoint SDKs across several library ecosystems. Unlike standalone
applications that ship a checked-in lockfile, published libraries resolve dependencies
against consumer environments. To prevent unannounced breakage:

1. Resolved graph reporting: every unpinned SDK job in CI reports its resolved dependency
   graph (`pip freeze` for Python, `go list -m all` + `go mod graph` for Go,
   `gem dependency --list` for Ruby, `mix deps.tree` for Elixir, `dart pub deps` for
   Flutter/Dart). This makes the exact resolved set visible in every CI run.

2. Lowest-supported-bound verification: ecosystems with native or standard lowest-bound
   resolution tooling test the minimal declared dependency bounds in CI (`lowest-supported-bounds` job).
   - Go: `go.mod` specifies minimal dependency versions, and `go mod tidy -compat=1.21`
     plus `go test` exercises the lowest bound.
   - Python: `uv pip install --resolution lowest` resolves and installs the minimum
     permissible dependency versions for test suites.

3. Principled residual: ecosystems lacking standard lowest-bound resolution tools
   (Ruby Bundler lacks a native lowest-resolution resolver; Elixir Hex/Mix resolves
   latest compatible; Dart/Flutter pub resolves highest compatible without manual constraint
   downgrades) are audited manually during release review.

## Pre-release checklist

1. CI green on the release SHA (tests, clippy, fmt, contract purity, header drift).
2. `cargo deny check` clean (advisories, licenses, bans, sources) per `deny.toml`.
3. `tools/codegen/check-abi-version.sh` passes (every `HOP_ABI_VERSION` copy, every
   wrapper's bound surface, and every doc claim agree with `cabi.rs`).
4. `CHANGELOG.md` `[Unreleased]` promoted to the new version + date.
5. `Cargo.toml` version bumped and the git tag matches it.
6. For any wire/ABI change, the wire-stability test was updated deliberately and the
   release notes call out the break.
7. The canonical native workflow succeeded and its attached Sigstore bundle verifies
   the exact source SHA, run attempt, and complete release inventory.
