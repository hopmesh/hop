# Runbook: quota and 429 / wake-churn

Symptom: relay regions return HTTP 429, or you see "wake-churn" (regions being
woken and dialed repeatedly, cold-start storms, elevated 5xx). This is the D-429
class of issue. This runbook exists mostly to stop the wrong fix.

## The wrong fix (do NOT do this)

Do NOT raise `max_instances_per_region` to absorb 429s.

Each relay keeps presence and the bundle hot-path IN MEMORY per process. A second
instance in a region is a second, disconnected node: split-brain. Raising the
ceiling is WORSE than the 429s, not a fix. This is called out directly in
`hopmesh/platform/infra/variables.tf`:

> D-429: raising this is NOT the fix, it would be worse than the 429s.

`max_instances_per_region` stays pinned at `1` until the relay shares its
directory/store across instances (cross-instance directory/store sharing is a
separate project, not an ops lever).

## The actual causes and levers

There are two contributing causes; both are already mitigated by the default
config, so if you see 429/wake-churn, first confirm the defaults are still in place.

1. Relay-to-relay full-mesh dialing. Controlled by `mesh_fanout` in
   `hopmesh/platform/infra/variables.tf`. The safe default is `0` (handoff-only: regions do not
   dial each other, so no full-mesh wake storm). If someone raised it, a large
   value re-creates the 429 load. Lever: set `mesh_fanout = 0`, or a small value
   (2-3) at most for the partial-mesh epidemic. Never a large value.

2. Pull-on-wake dialing scaled-to-zero peers. Waking a sleeping region to pull
   held bundles within the registry TTL churns cold starts. The mesh fan-out is
   defined to dial only CURRENTLY-ONLINE peers (never wake a sleeping one), which
   is what keeps this bounded. Confirm no code path is waking sleeping peers.

## What to check when 429s appear

1. Are the defaults intact?
   ```sh
   grep -A2 'max_instances_per_region\|mesh_fanout' hopmesh/platform/infra/variables.tf
   grep 'TF_VAR_max_instances_per_region\|TF_VAR_mesh_fanout' hopmesh/platform/infra/cloudbuild.trigger.yaml
   ```
   Expect `max_instances_per_region = 1` and `mesh_fanout = 0` (or unset, which
   uses the safe defaults). If either was overridden, that is your regression.
2. Is the 429 coming from Cloud Run's own concurrency cap, or from downstream
   Firestore quota? Check the region's Cloud Run logs and Firestore quota in the
   console. Firestore throttling shows up as "... FAILED" log lines from handoff /
   presence / §39-P5 pull.
3. Leave the check from outside as it is: one check, on the public address
   `https://relay.hopme.sh/readyz`, every 15 minutes (`google_monitoring_uptime_check_config.relay`
   in `infra/observability.tf`). It exists only while relays are on. With one region it wakes
   nothing: `hop-example` holds an open link to the relay, so that instance is already running. With
   several regions each of the six places reaches the region nearest to it, and a region that nothing
   else is connected to is woken up to four times an hour by each place that reaches it. Do NOT add a
   check per region or a faster one. `tools/infra-authority-guard.py` refuses both.

## If 429s persist with defaults intact

Check the Cloud Run service's `maxInstanceRequestConcurrency` setting and active
requests. The relay template sets it to 1,000 requests per instance. Each
WebSocket link occupies one request, and other requests share that limit. The
relay's own admission limit is 1,024 connections, not a guarantee that the
instance has capacity for 1,000 links. Do not add instances: that causes
split-brain. Escalate sustained capacity pressure to the cross-instance
directory/store sharing project.

## 429 on every path at once, after one 503

Seen on 2026-12-26 for 40 minutes and on 2026-12-27 for 8. The request log shows one answer 503
("the HTTP response was malformed or connection to the instance had an error"), and from then on
429 for every request, `/readyz` included, while the relay's own `stats:` lines keep coming and its
open links stay up. The relay had closed one request with nothing written. Cloud Run then sent that
instance nothing more, and with one instance per region nothing else could take the requests until
the instance's last open request ended (the platform cuts a link at 3,600 seconds) or a deploy
replaced it. That is what the logs of those two days show, twice. It is not in the platform's
documentation, so read it as what was seen and not as a rule.

Both times the unanswered request was the 65th plain HTTP request in ten minutes. An internet scan
had taken all 64 log viewer slots, because every request that was not a probe or an upgrade got the
log stream and held a slot for ten minutes. A relay with the fix (hopmesh/hop#592) answers a request
it does not serve with 404 and gives it no log viewer slot. It answers a full log pool, a full mesh
cap, a relay that cannot take custody and a failed upgrade in HTTP as well;
`services/hop-relayd/README.md` lists the answers.

The request counts show the same shape a third time, at about 14:00 UTC on 2026-12-23: one 503, two
requests refused, and 64 answers of 200 ending in the twenty minutes after. The log of that day was
gone before anyone looked for the request, so that one is read from counts alone.

Some closes are still silent: a connection that sends no byte in 5 seconds, a peer that has gone
away, an answer whose write fails, and a connection accepted when the relay cannot start a thread.
So this can recur. If it does, find the 503 in the request log, read its method and path, and send
the same request to a relay on loopback. Do that within three days: the relay's logs are kept for 3
days, and after that only the counts are left (`docs/runbooks/incident-response.md` says what
reaches how far back). To get the relay back at once, deploy: a new revision replaces the instance.
Do not raise `max_instances_per_region`.

The relay's own 503 answers count toward "Relay Cloud Run 5xx", which emails at more than 20 in
five minutes for one service, so a flood of plain `GET /` at a full log pool can raise it. They do
not count toward "Relay refused connections (429)", which counts the platform's 429 only. The
relay's 400, 404, 408 and 431 answers count toward neither.

## Alerting

"Relay refused connections (429)" emails when Cloud Run answers a relay service's requests with 429
more than 3 times in ten minutes. The number is low on purpose: in each of the eight outages of
2026-12-22 and 23 nearly every client was refused, and the count was 5 to 12. Those eight were a
different fault from the one above: the store reused a Google token past its life, and each instance
failed about 30 minutes after it started (hopmesh/hop#462). "Relay fails the
outside check" emails when two or more of the six places that ask `https://relay.hopme.sh/readyz` get
no ready answer. It says nothing if the six places stop reporting at all. To silence it without
removing it, set `enabled = false` on the policy in `infra/observability.tf`; the deploy accepts that
as a change in place, and refuses to delete the check or the policy while relays are on. The other
three policies are "Relay FAILED ops (handoff/spool/presence)", "Relay Cloud Run 5xx", which counts
class 5xx only, and "Relay crash/restart loop". With the `ALERT_EMAIL` secret unset, no policy exists
at all. See `infra/observability.tf`.
