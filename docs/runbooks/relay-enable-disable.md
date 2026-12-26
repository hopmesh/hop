# Runbook: enable and disable the relay fleet

The relay fleet is controlled by the `RELAYS_ENABLED` repository variable in `hopmesh/hop`.
The runtime deploy workflow requires the exact value `true` or `false`; it does not supply a
workflow default. OpenTofu's `relays_enabled` variable defaults to `false` outside that workflow.
A variable change does not itself trigger a deployment.

## Preconditions

- The owner authorizes the alert address, region list, and expected infrastructure spend.
- Set the repository secret `ALERT_EMAIL` to an operational email address and the repository
  variable `RELAY_REGION_ALLOWLIST` to a nonempty JSON array such as `["us-central1"]`.
  Confirm the secret is configured and read the region variable back. Although OpenTofu treats
  an empty region list as all available regions, the production workflow rejects it when relays
  are enabled.
- Confirm `MAX_INSTANCES_PER_REGION` and the configured relay identity version are appropriate.
  The workflow requires both and does not supply a default. Confirm the identity secret version
  exists before enabling the fleet.
- Open the public status page, `https://hopme.sh/status/`. It checks the relay from the browser
  that opens it. While relays are off it must say `Something answered at the relay's address, but
  it was not the relay.` That sentence shows the page can report a missing relay.

`runtime-deploy.yml` forwards `ALERT_EMAIL` as `TF_VAR_alert_email`. A configured email creates
the notification channel and four alert policies even while relays are off. The check from outside
and its policy, the fifth, exist only while relays are on: with relays off the relay's address is
served by `hop-example`, every result would be a failure, and stored failures would email at the
next switch on whatever the relay did. The 5xx policy
sums relay request counts across response codes per service and alerts when more than 20 occur
in a five-minute window. The short-retention log bucket remains in place when relays are off;
the sink and exclusion are removed on disable.

## Prepare alerting before enabling relays

1. Keep `RELAYS_ENABLED=false`, configure the email and region list, and land an ordinary change
   on `main`. A successful `CI` push triggers `Runtime deploy (hop canonical)`.
2. Check the runtime deployment and confirm the email notification channel and the four alert
   policies (FAILED ops, 5xx, restart loop, 429) exist in Cloud Monitoring. A plan that creates the
   relay frontend is rejected when it creates or lacks any of the five. This prevents enabling
   listeners in the same apply that first provisions alerting. The check from outside and its policy
   are created by the plan that creates the frontend. In the first minutes after that apply, while
   the load balancer starts serving the relay, the check can fail from two places and email. That
   email is true, and the incident closes when the next results pass.
3. Check that every runtime deploy run has finished. This must print `0`:
   ```sh
   gh run list --repo hopmesh/hop --workflow runtime-deploy.yml --limit 20 --json status \
     --jq '[.[] | select(.status != "completed")] | length'
   ```
   A run that already exists when the variable changes can still deploy with the old value, so
   wait for `0` before changing it. Then set `RELAYS_ENABLED=true` and land another change on
   `main`. The deploy job prints the value it used as `RELAYS_ENABLED` in its environment. Read
   it there before treating a run as the one that enabled relays:
   ```sh
   gh run view <run-id> --repo hopmesh/hop --log | grep -m1 'RELAYS_ENABLED: '
   ```
   Monitor that runtime deployment through its saved plan, apply, revision readback, and public
   probes. The probe step first waits up to ten minutes each for `example.hopme.sh` and
   `dashboard.hopme.sh` to answer, because the listener swap described below takes them off the
   air. With relays on, it then waits up to ten minutes for
   `https://relay.hopme.sh/healthz` to answer 200 with the header `X-Hop-Service: hop-relayd`,
   then verifies the relay WebSocket upgrade and its accept header. The header is what tells the
   relay apart: while the relay backend is not live, the load balancer sends that host to
   `hop-example`, which also answers `/healthz` with 200 and completes a WebSocket upgrade.
4. Check the channel and policies again, and exercise a message exchange between two nodes.
   Confirm `delivered=true` and `forwardHops=2`. That exchange is the proof that the relay
   carries messages. The deploy probe and the status page show only that the relay answers.
5. Reload `https://hopme.sh/status/`. It must say `The relay answered at <time>.`

Two copies of `relaymac` on one Mac are enough for that exchange; no handset is needed. From the
repository root, build the Apple frameworks from the current core as the CI Apple job does, build
the tool once, and run it twice:

```sh
HOP_SQLCIPHER=0 bash sdk/apple/build-xcframework.sh
HOP_SQLCIPHER=0 bash tools/build-xcframework.sh
sdk/apple/with-local-framework.sh swift build --package-path ../../drivers/apple/HopDriver --product relaymac
drivers/apple/HopDriver/.build/debug/relaymac listen
drivers/apple/HopDriver/.build/debug/relaymac <address>
```

Do not skip the two framework scripts. The framework and Swift bindings committed under
`drivers/apple/HopDriver` are older than the core, so a build without them links an old core, and
a build that swaps in only a newer library stops at start with `UniFFI API checksum mismatch`.
`tools/build-xcframework.sh` rewrites those tracked files; restore them before committing.

On macOS 27 with Xcode 27.3 both framework scripts stop with `can't find crate` for a proc macro,
because the stripped host libraries no longer load there. Prefix each of the two with
`CARGO_PROFILE_RELEASE_BUILD_OVERRIDE_STRIP=false`. That setting covers build scripts and proc
macros only.

The listener prints `address=<address>` and keeps running. Start the sender in a second terminal
with that address. It exits 0 after printing `DELIVERED delivered=true forwardHops=2`, and exits 3
with `TIMEOUT delivered=false` when nothing is delivered within 120 seconds. Each run uses a fresh
random identity and keeps its files in a throwaway home under the temporary folder, so it reads no
message from an earlier run. Both copies dial `wss://relay.hopme.sh/` unless `--relay <url>` names
another relay, so a `TIMEOUT` while the fleet is off is the expected result.

The off-state and relay-state HTTPS forwarding rules share the same addresses. During the swap,
`example.hopme.sh`, `dashboard.hopme.sh`, and `relay.hopme.sh` have a service gap. On 2026-12-22
it lasted about five and a half minutes: the old forwarding rules were destroyed at 19:35:11 UTC,
the new ones were created at 19:38:25 UTC, the hosts then failed the TLS handshake and answered
404, and all three answered 200 by 19:40:59 UTC. Plan the switch for a time when that gap is
acceptable. A failure reporting that
an address is already in use can leave a partial apply. Re-run the failed job; the plan guard
permits only exact obsolete listener and relay-resource deletions for the selected switch value,
never a replacement. Relay enablement also keeps `hop-example` and `hop-accountd` warm.

## Planning and rollback

Pull request validation checks the workflow and OpenTofu configuration without cloud credentials;
it does not produce a production plan. A permitted manual `plan` dispatch of the canonical runtime
workflow on `main` creates and inspects a saved plan in the job. The workflow does not publish that
plan as an artifact. Production deployment and OpenTofu apply run through GitHub Actions, not a
workstation.

To roll back, set `RELAYS_ENABLED=false` and land an ordinary change on `main`. Monitor the runtime
deploy and its revision readback. The relay services, regional backends, NEGs, the relay listener
chain, and the check from outside with its policy are removed, while the off-state listener resumes
serving the other applications. The shared
addresses, certificates, DNS, and relay log bucket remain. If the listener swap fails because an
address is in use, re-run the failed job. Verify the off-state listener and application endpoints;
a plain HTTP HEAD request is not evidence that a WebSocket upgrade is unavailable. With relays off,
`https://relay.hopme.sh/healthz` still answers 200 and a WebSocket upgrade there still completes,
both from `hop-example`. The missing `X-Hop-Service: hop-relayd` header is the evidence that the
relay is gone, and the status page says `Something answered at the relay's address, but it was not
the relay.`
