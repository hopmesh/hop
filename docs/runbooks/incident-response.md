# Runbook: incident response (relay fleet)

Use this when delivery is failing, a region is crash-looping, or the fleet is
otherwise misbehaving. The fleet is honest-but-curious infrastructure; it stores
sealed bundles and routes toward recipients. It cannot read content, so an
incident is about availability and metadata, not message confidentiality.

## First 5 minutes: triage

1. Is the fleet even supposed to be on? Check the repository variable in `hopmesh/hop` (the sole deploy authority; `hopmesh/monorepo` is archived and no operational action may target it):
   ```sh
   gh api /repos/hopmesh/hop/actions/variables/RELAYS_ENABLED --jq .value
   ```
   If empty or `false`, the fleet is intentionally torn down (P2P test phase). "No relay
   delivery" is expected, not an incident. Clients still dial and retry-loop.
2. Is the relay itself answering at the anycast endpoint?
   ```sh
   curl -si https://relay.hopme.sh/healthz
   ```
   The relay answers `200` with the header `x-hop-service: hop-relayd` and the body `ok`. A
   `503` with that header is the relay saying it is not ready; the body gives the reason. A
   `200` without the header is not the relay: while the relay backend is not live, the load
   balancer sends this host to `hop-example`, which answers `/healthz` with `200` and `ok` too.
   No connection at all points at the load balancer, certificate, or DNS layer (which
   survives an OFF cycle). The relay answering while delivery fails points at Firestore
   or regional Cloud Run instances.
3. Which regions are unhealthy? Check Cloud Run in the Google Cloud Console (project `hop-mesh`)
   for revisions that are erroring or stuck. More than 20 responses of class 5xx from one relay
   service in five minutes trigger the "Relay Cloud Run 5xx" alert policy. More than 3 responses of
   429 in ten minutes trigger "Relay refused connections (429)". Two or more of the six places that
   ask `https://relay.hopme.sh/readyz` every 15 minutes getting no ready answer trigger "Relay fails
   the outside check". All three are defined in `infra/observability.tf`.
4. Check the status page, `https://hopme.sh/status/`. It runs the health check above from the
   browser that opens it and says what answered. It shows incident notes only when
   `apps/web/site/src/data/status-notes.js` has entries, so declaring an outage there means
   landing a change to that file. An agent may post what a check shows: which check, what it got,
   and when. A note that names a cause or says something is repaired waits for the owner.

Note on the activity log: `curl -sN https://relay.hopme.sh/` streams the relay's public log
to anyone. By default it shows only the node's identity, its aggregate counters, and its start
and stop lines. Per-event lines, which carry traffic metadata, appear only when the relay runs
with `HOP_PUBLIC_LOG_STREAM=1`; the deploy does not set it. If someone has set it, treat the
output as sensitive and do not paste it into public tickets.

Note on how far back each record reaches: the relay's Cloud Run logs, request lines included, go to
a bucket that keeps them for 3 days (`relay_short` in `infra/observability.tf`). A read of an older
day returns nothing, and that is not the same as nothing having happened. The request counts (Cloud
Run's `request_count` metric, by response code, with no path) and the alert record are kept longer:
on 2026-12-28 both still reached back to the relay's first day, 2026-12-22. Use them for anything
older than three days.

## Common incidents

### A region crash-loops on cold start

Likely causes, in order:

- Identity split-brain: If a new relay identity secret version was created,
  regions cold-starting with `relay_identity_version=latest` pick up a different
  identity and orphan their Firestore partition and registry entries. Fix: pin
  `TF_VAR_relay_identity_version` to the known-good version number in
  the deploy workflow (`runtime-deploy.yml`, via repository variable
  `RELAY_IDENTITY_VERSION`), then trigger deployment. Do not re-seed. No operational command may target `hopmesh/monorepo`.
- Firestore IAM or quota failure: Handoff, presence, and pull operations log
  "FAILED" and serve degraded. Check the runtime service account's Firestore permissions
  and project quota. If the `ALERT_EMAIL` secret is unset, these errors will not generate pages
  and must be diagnosed from Cloud Run logs.
- Defective image: The deploy records immutable container digests and the source commit.
  Roll back by pushing a revert commit to `main` in `hopmesh/hop`; the deploy builds
  changed inputs or keeps the recorded digest if they match.
  No push or deployment action may target `hopmesh/monorepo`.

### Delivery works region-locally but not cross-region

All regions share one identity and one Firestore database, so a bundle sealed in one
region should deliver from any other. If cross-region delivery fails but same-region
works, suspect identity split-brain (above) or a Firestore partition problem, not
routing.

### Half-applied infrastructure (load balancer or fleet in a mixed state)

This is the destroy-time-cycle failure mode. If a `tofu apply` errored partway and
left the load balancer chain half-built:

1. Do not push more changes on top immediately.
2. Inspect the failed job logs in GitHub Actions under `runtime-deploy.yml` in `hopmesh/hop`.
3. Re-run the pipeline with the same `relays_enabled` setting (do not toggle it mid-recovery).
   The chain is designed to converge when the complete count-gated set is applied
   together. See `docs/runbooks/relay-enable-disable.md` for the cycle explanation.

## Rollback

There are two primary rollback procedures depending on whether the issue is code or configuration:

1. **Fleet disable rollback (fastest operational mitigation)**:
   In `hopmesh/hop`, set the repository variable `RELAYS_ENABLED` to `false` and re-run
   `runtime-deploy.yml`. This tears down all regional Cloud Run services while keeping the anycast
   IP addresses and DNS records intact. No operational action may target `hopmesh/monorepo`.
2. **Code rollback (git revert)**:
   Revert the problematic commit on `main` in `hopmesh/hop` and push. This triggers
   CI, which upon success triggers `runtime-deploy.yml` to build changed image inputs
   or keep matching recorded digests, and re-apply OpenTofu. Because state is stored in
   `gs://hop-mesh-tfstate/relay-fleet`, the apply reconciles the fleet cleanly.

## After the incident

- If alerting was unconfigured and operators were unaware of failures, ensure `ALERT_EMAIL`
  is set in `hopmesh/hop` repository secrets so future incidents generate pages.
- Capture the timeline and root cause in an incident report.
- Verify whether CI gates prevented or could have prevented the failure before deployment.
