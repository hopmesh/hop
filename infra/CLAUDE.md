# Hop production infrastructure

`hopmesh/hop` is the only deployment authority. No workflow in the private source repository or the
frozen legacy monorepo may apply these roots.

## Roots

- `infra/` owns runtime Cloud Run services, load balancing, DNS, certificates, observability, and the
  BigQuery usage dataset. State: `gs://hop-mesh-tfstate/relay-fleet`.
- `infra/bootstrap/` owns APIs, IAM, service accounts, secret containers, Cloud SQL, Firestore policy,
  Artifact Registry, and GitHub Actions federation. State: `gs://hop-mesh-tfstate/bootstrap`.
- The private billing root stays at the commit in `infra/private-source.lock`. It is applied only by a
  workflow defined in this repository. State: `gs://hop-mesh-tfstate/billing`.

The private commercial source also stays at that exact platform commit. `runtime-deploy.yml` checks it
out after public images are built, verifies the pin, stages exactly the 57 manifest files, and then
builds accountd and console. A platform commit cannot deploy until a reviewed hop PR changes the pin.

## Deployment

A green `CI` run on a push to `main` triggers `.github/workflows/runtime-deploy.yml`. The workflow
checks out the exact green commit, reuses public image digests when their recorded inputs match, and
otherwise builds them before private source enters the workspace, then builds commercial images.
All image references are immutable Artifact Registry digests. Deploys run
one at a time, and a green commit can deploy after `main` has moved on. Manual runs still require the
tip of `main`. An apply that would move a live service to an older commit is refused; a service with
unverifiable provenance can be replaced only by the tip. The runtime apply records both
`hop-source-sha` and `hop-private-source-sha` on every Cloud Run service and reads them back before
reporting success.

The relay fleet is ON since 2026-12-22: `RELAYS_ENABLED` is `true`, `RELAY_REGION_ALLOWLIST` names one
region (`us-central1`) and `MAX_INSTANCES_PER_REGION` is 1. The owner flips the repository variable.
The preconditions, the checks after a flip and the way back are in
`docs/runbooks/relay-enable-disable.md`.

Bootstrap changes use `.github/workflows/bootstrap-apply.yml` from hop `main`. The final authority
state admits only `hopmesh/hop` through the provider condition and only `refs/heads/main` through the
service-account bindings. Pull-request validation is credential-free.

Billing and Resend changes use workflows in hop and source from the pinned private commit. They fetch
vendor credentials from Secret Manager after WIF authentication. They never use GitHub repository
secrets for Stripe or Resend. The publish dispatch operation proves the pinned private root matches
applied state using offline placeholder credentials and republishes existing price identifiers without
reading vendor secrets. `billing-publish.yml` dispatches it from `main` when `private-source.lock`,
`tools/private-source-pin.py`, `billing-catalog.yml` or `billing-publish.yml` changes there, so a pin
move needs no dispatch by a person. The workflow token can ask for `publish` only: `plan` and `apply`
are refused from it, are dispatched by the owner, and run only from the tip. The publish is held to
its three inputs on `main` (the lock, `tools/private-source-pin.py`, `billing-catalog.yml`), not to
the tip: an unrelated merge does not stop it, a merge that changes one of the three does, and that
merge starts a new publish. The runtime deploy's price version step waits up to ten minutes for the
version that names its pin, then goes on and lets the plan's precondition decide. Do not shorten that
wait or drop the compare: `tools/runtime-deploy-guard.py` pins the step. A pull request's catalog
validation run has its own concurrency group, so it cannot replace a waiting publish.

## Rules

- Never run local `tofu apply`. Deployment and bootstrap mutations run in reviewed GitHub Actions.
- Never commit commercial source, `infra/billing`, credentials, pricing values, or generated tfvars.
- Never read the private billing state from runtime. Billing publishes only three public Stripe price
  identifiers to the versioned `hop-billing-price-ids` Secret Manager container.
- Keep all backend bucket and prefix values exact. Changing a prefix creates a second state authority.
- Keep the 76 runtime resource addresses and 20 removed addresses equal to their manifests. Every
  removed block keeps `destroy = false`.
- Runtime images use digest references only. Missing digests are fatal.
- Run `python3 tools/infra-authority-guard.py` and its self-test for every infra change.
