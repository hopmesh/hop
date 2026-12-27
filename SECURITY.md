# Security Policy

Hop is a metadata-privacy messaging mesh. Security and privacy are the product,
so we treat vulnerability reports as first-class and respond quickly.

## Supported versions

Hop is pre-1.0 and ships from `main`. There is one supported line at a time:
the latest tagged release plus the current `main`. Older tags are not patched;
upgrade to the latest tag or `main` to receive fixes.

| Version              | Supported          |
|----------------------|--------------------|
| latest tag + `main`  | Yes                |
| any earlier tag      | No (upgrade)       |

The wire format is versioned independently of the crate version. CI tests the previous
stable release's wire vectors and checks C ABI version consistency. See the
[compatibility policy](https://hopme.sh/docs/compatibility/) for the tested release,
platform minimums, and limits.

## Reporting a vulnerability

Do NOT open a public GitHub issue for a security or privacy vulnerability.

Report privately, in order of preference:

1. GitHub private vulnerability reporting: open the repository's Security tab and
   use "Report a vulnerability" (GitHub Security Advisories). This is the preferred
   channel because it keeps the report, the fix, and the coordinated disclosure in
   one place.
2. Email `jason@waldrip.net` with the subject prefix `[hop-security]`. If you want
   an encrypted channel, say so in a first low-detail message and we will arrange one.

Please include:

- a description of the issue and the component (core protocol, a bearer, a driver,
  the relay/services, infra, or a client app),
- the impact you believe it has (confidentiality, integrity, availability, or
  metadata/traceability),
- a proof of concept or the minimal steps to reproduce,
- the commit SHA or tag you tested, and the platform.

## What to expect

- Acknowledgement of your report as soon as we have triaged it.
- An initial assessment (confirmed / needs-info / not-a-vuln) once we reproduce.
- Coordinated disclosure: we will agree a disclosure date with you, ship the fix
  on `main` (and a tag), then publish an advisory. We credit reporters who want it.
- Public advisories (GHSAs) are published for externally-reported vulnerabilities
  undergoing coordinated disclosure. Internal audit findings, dogfooding fixes, and
  pre-release hardening items are tracked in CHANGELOG.md with finding identifiers
  (see `docs/audit-history.md`).

We ask that you give us a reasonable window to remediate before public disclosure,
and that testing does not exfiltrate other users' data, degrade the live relay
fleet, or violate anyone's privacy.

## Threat model summary

Hop's full design and threat model live in `DESIGN.md` (see especially the
metadata-privacy sections, "§39", on untraceable-by-default delivery) and in
`MECHANISMS.md`. The short version:

- End-to-end content is always forward-secret (Double-Ratchet). A send without a
  ratchet is an error, never a static-seal fallback.
- Private delivery hides addresses in the outer header, but does not guarantee
  anonymity. Its one-byte mailbox bucket is fixed across days. An observer with N
  candidate addresses can narrow the recipient to roughly N/256, potentially one.
  Relays also see IP address and timing, can correlate an undelivered bundle offered
  again after reconnect, and see the sender named in a phone's channel post.
  Apps at version 0.0.7 and earlier and new apps can miss relay-spooled messages to
  each other until the older app updates.
- A private delivery ACK carries a recipient-only CDH proof, so an attacker who learns a
  sender's address cannot forge a Delivered receipt (core-protocol-r2-04).
- Bearers (BLE, LAN, relay, and others) are transports only. Compromise of a bearer
  or the relay fleet must not break content confidentiality or integrity; it can, by
  construction, observe coarse traffic timing and the metadata a given bearer exposes.
- The relay fleet is honest-but-curious infrastructure. It stores sealed bundles and
  routes toward recipients; it cannot read content.
- Between updated peers, key agreement is hybrid X25519 and ML-KEM-1024 on links, sessions,
  private envelopes and addressed traffic, against someone who records now and breaks X25519
  later. No new session or call is made or accepted without ML-KEM; chats that already existed with
  an older peer continue classically.
- A peer that pinned your contact refuses sessions and calls claiming to be you without your
  ML-DSA-65 signature. Presence names, listing withdrawals, channel member posts, link identity and
  contacts never pinned remain Ed25519 only. `DESIGN.md` §4 lists what stays exposed.

### Known accepted risks (pre-production)

These are documented tradeoffs the team has accepted for the current test phase.
They are tracked and will be closed before a production release. They are listed
here so a reporter does not spend effort on already-known items:

- Hardware-held key storage (DONE, not an open risk). Client identity secrets and the
  SQLCipher at-rest key are now a random 32-byte secret generated once and wrapped by a
  non-exportable platform key: iOS Keychain / Secure Enclave
  (`drivers/apple/HopDriver/Sources/HopDriver/Keychain.swift`) and the Android Keystore,
  StrongBox when available (`drivers/android/hop-driver/.../KeystoreSecret.kt`, consumed by
  `HopBearer.deviceSeed`/`dbKey`). They are no longer derived from a device identifier, so a
  process that learns the device id cannot recompute them. One residual, tracked separately:
  a legacy install that predates this change migrates its old ANDROID_ID-derived value in as
  the stored secret so the address is preserved, so a device that was compromised before the
  migration is not retroactively healed.
- Signed-prekey rotation (DONE, not an open risk). The recognition SPK now rotates per
  epoch (`node.rs rotate_prekey_if_due`, wired into the node tick), retaining a bounded
  window of prior epoch secrets so in-flight sessions still open while old secrets age out.
- The relay fleet is deployed-off for a P2P-only test phase. Server-side hardening
  items (connection caps, per-source shedding, rate-limiter keying behind the load
  balancer) are tracked in the services runbooks.
- The marketing site and the sim frame load the Font Awesome Pro kit from
  `kit.fontawesome.com` as an unpinned external script (web-06 / web-r3-02). The kit URL
  is a dynamic loader whose bytes change per config, so an `integrity=` subresource hash
  cannot be applied; a compromise of that host could run arbitrary JS on the public site.
  This is the last unpinned executable third-party script (web fonts were self-hosted).
  Accepted for the pre-production phase; the fix is to self-host the used FA subset.

If you find something outside this list, we want to hear about it.

## Wire vectors and adversarial-input testing

The committed `core/hop-core/vectors/bundle-v16.json` corpus (tracked per BUNDLE_VERSION as `bundle-v<N>.json`) locks complete encoded bytes for every
current bundle destination and payload variant, plus stamped and unstamped carriage access, signed
adverts, reach records, private envelopes, ratchet layouts, stream layouts, HPS reach-ACK MACs and
publication signatures, and ID derivations. Fixed keys and nonces in that corpus are test data only.
Production sealing, recognition, signing-key generation, and ratchet steps still use the operating
system CSPRNG.

Check the corpus without changing files:

```sh
cargo run -p hop-core --example wire-vectors --features wire-vectors
```

Regeneration is intentionally separate and must follow a review of `BUNDLE_VERSION` and the exact byte
diff:

```sh
cargo run -p hop-core --example wire-vectors --features wire-vectors -- --generate
```

Run the deterministic, iteration-bounded fuzz smoke lane for all five targets:

```sh
cargo install cargo-fuzz --locked --version 0.13.2
rustup toolchain install nightly-2026-07-07 --profile minimal
FUZZ_RUNS=256 FUZZ_SEED=424242 bash tools/fuzz-smoke.sh
```

The targets cover bundle decode and verification, link packet/frame/fragment reassembly, Double Ratchet
header and ciphertext authentication, store mutation and atomic batch sequences, and adversarial C ABI
pointer/length combinations. Crashes, unbounded allocation, authentication state advancement after a
failed decrypt, partial store commits, or accepted malformed wire records are security issues and should
be reported through the private channels above. Corpus improvements and non-security coverage gaps may
use a normal pull request.
