# Runbook: enable and disable the relay fleet

The relay fleet is controlled by the `RELAYS_ENABLED` repository variable in `hopmesh/hop`.
The runtime deploy workflow requires the exact value `true` or `false`; it does not supply a
workflow default. OpenTofu's `relays_enabled` variable defaults to `false` outside that workflow.
A variable change does not itself trigger a deployment.

## Preconditions

- The owner authorizes the alert address, region list, and expected infrastructure spend.
- Set `ALERT_EMAIL` to an operational email address and `RELAY_REGION_ALLOWLIST` to a nonempty
  JSON array such as `["us-central1"]`. Read both variables back. Although OpenTofu treats an
  empty region list as all available regions, the production workflow rejects it when relays
  are enabled.
- Confirm `MAX_INSTANCES_PER_REGION` and the configured relay identity version are appropriate.
  The workflow requires both and does not supply a default. Confirm the identity secret version
  exists before enabling the fleet.
- Confirm the public status reporting required for the launch is available.

`runtime-deploy.yml` forwards `ALERT_EMAIL` as `TF_VAR_alert_email`. A configured email creates
the notification channel and three alert policies even while relays are off. The 5xx policy
sums relay request counts across response codes per service and alerts when more than 20 occur
in a five-minute window. The short-retention log bucket remains in place when relays are off;
the sink and exclusion are removed on disable.

## Prepare alerting before enabling relays

1. Keep `RELAYS_ENABLED=false`, configure the email and region list, and land an ordinary change
   on `main`. A successful `CI` push triggers `Runtime deploy (hop canonical)`.
2. Check the runtime deployment and confirm the email notification channel and all three alert
   policies exist in Cloud Monitoring. A plan that creates the relay frontend and creates or
   lacks the alert channel or a policy is rejected. This prevents enabling listeners in the
   same apply that first provisions alerting.
3. With the deployment queue empty, set `RELAYS_ENABLED=true` and land another change on `main`.
   Monitor the runtime deployment through its saved plan, apply, revision readback, and public
   probes. The deploy verifies the relay WebSocket upgrade and its accept header.
4. Check the channel and policies again, and exercise a message exchange between two nodes.
   Confirm `delivered=true` and `forwardHops=2`.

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
`example.hopme.sh` and `dashboard.hopme.sh` may have a service gap. A failure reporting that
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
deploy and its revision readback. The relay services, regional backends, NEGs, and relay listener
chain are removed, while the off-state listener resumes serving the other applications. The shared
addresses, certificates, DNS, and relay log bucket remain. If the listener swap fails because an
address is in use, re-run the failed job. Verify the off-state listener and application endpoints;
a plain HTTP HEAD request is not evidence that a WebSocket upgrade is unavailable.
