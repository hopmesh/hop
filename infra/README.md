# Hop production infrastructure

All production deployment workflows live in `hopmesh/hop`. The private `hopmesh/platform` repository
stores commercial source and billing configuration at the exact commit in `private-source.lock`; it
has no deployment authority after cutover. The frozen legacy monorepo remains readable pending
archive, then remains only as a historical ref and release trust anchor.

## State ownership

| Root | State prefix | Purpose |
|---|---|---|
| `infra/` | `relay-fleet` | Runtime services, load balancer, DNS, certificates, observability, usage data |
| `infra/bootstrap/` | `bootstrap` | APIs, IAM, WIF, service accounts, secret containers, Cloud SQL, Firestore policy |
| pinned platform `infra/billing/` | `billing` | Stripe catalog, Resend domain, billing outputs |

All three use the versioned `hop-mesh-tfstate` bucket. The bucket and prefixes are authority
boundaries and are pinned by `tools/infra-authority-guard.py`.

## Source boundary

The public repository keeps unchanged relay and example image digests, or builds them before checking
out private source. A kept digest must still exist in the registry. The registry has no cleanup policy;
do not add one that removes a recorded digest. If a recorded digest is gone, bump `rebuild` in
`tools/runtime-images.json` so the next deploy builds the image. The workflow then
checks out `hopmesh/platform` at the full commit in `private-source.lock`, verifies the repository,
commit, cleanliness, regular-file contract, and 57-file source manifest, and stages accountd,
billingd, and console into the exact public commit. No branch or short SHA is accepted.

A commercial source change requires two reviewed merges: the private source change, then a hop PR
updating `private-source.lock`. Only the second merge can deploy.

The second merge cannot deploy until the price payload names the new pinned commit: the runtime plan
has a precondition on it (`infra/console.tf`). `billing-publish.yml` supplies that payload. It runs
on `main` when one of four files changes there: `private-source.lock`, `tools/private-source-pin.py`,
`billing-catalog.yml`, or `billing-publish.yml` itself. At the merge it dispatches
`billing-catalog.yml` with `operation=publish`. The workflow token can ask for `publish` and nothing
else: `billing-catalog.yml` refuses `plan` and `apply` from it, and those are dispatched by the owner
and still run only from the tip of `main`. The publish makes no vendor call, refuses when the pinned
billing root differs from applied state, and writes a new numeric version of
`hop-billing-price-ids`. It does not stop because an unrelated merge landed after it started. It
stops when the tip of `main` differs from the commit it runs at in any of the three files it takes
from this repository: the lock, `tools/private-source-pin.py` and `billing-catalog.yml`. A change to
one of those starts a new publish, which is why they are in the dispatcher's list. A second publish
of the same pin adds a version with the same content.

The deploy for the pin move starts after CI. Its step `Resolve the highest enabled billing price id
version` waits for the version that names the deploy's pinned commit: it reads the highest enabled
version every 15 seconds, for up to ten minutes. When it cannot read that version it does not wait.
When no version names the pin in time it goes on with the highest one and the plan's precondition
refuses the deploy, as it did before the wait existed. So a deploy whose pin the highest enabled
version does not name, because its publish failed or because a later pin move was published first,
stops about ten minutes later than it used to.

Dispatched catalog runs share one concurrency group, so one at a time reaches the publication. A
pull request's validation run has a group of its own, so it cannot take the place of a waiting
publish.

If the publish fails, the deploy resolves all four images, waits those ten minutes, and then stops
at `Create saved runtime plan` with `hop-billing-price-ids must contain the three Stripe price ids
produced from the pinned private source commit`. Read the failed `Billing catalog and Resend` run.
When it says the pinned billing root differs from applied state, the owner dispatches a keyed
`apply`, which publishes as its last step. For any other failure, re-run the `Billing publish after
a pin move` run from the Actions page: it dispatches a new publish at the tip. The next runtime
deploy reads the highest enabled version: re-run the failed deploy, or let the next merge start one.

A failed private image build names the image and withholds its output, because that output is
commercial source. To read the real error, reproduce the build where `hopmesh/platform` is readable:
check out the pinned commit, stage it into a checkout of the same hop commit the way the
`Verify and stage pinned commercial source` step does, and build that image's Dockerfile.

## Runtime apply

`runtime-deploy.yml` runs after the required `CI gate` succeeds on a push to hop `main`, or by a typed
manual dispatch from hop `main`. It reuses unchanged public image digests or builds new ones, builds
the two commercial images, resolves immutable digests, plans
against the `relay-fleet` state, rejects unintended deletion or replacement, applies the saved plan,
and reads back both source labels from every live Cloud Run service. Its last two steps read the
revisions: a service whose template did not change must have kept its revision, and every relay
revision except the one just applied must have stopped (its `Ready` condition carries the reason
`RETIRED`, or it failed and never came up). While one still runs, the step opens a connection on
that region's own address every round, because a new relay process takes over only once it has a
connection, and it waits up to 17 minutes. A replaced relay that is still running after that fails the
deploy, because the clients it holds cannot reach the clients on the new one. The step reads
revisions, so it cannot see a second instance of the revision that was applied.

The relay fleet stays disabled unless the owner explicitly sets `RELAYS_ENABLED=true` after the
preconditions in `docs/runbooks/relay-enable-disable.md` are satisfied. The example, account backend,
and console remain managed while relays are disabled.

## Bootstrap and billing

`bootstrap-apply.yml` is manual for cloud plans and applies. Its final state admits only hop main to
runtime, bootstrap, and billing service accounts. Bootstrap inputs are non-secret repository
variables, fixed defaults, and enabled Secret Manager version numbers queried after authentication.
There is no opaque `BOOTSTRAP_TFVARS` blob.

`billing-catalog.yml` and `resend-domain.yml` originate in hop but use the pinned private billing root.
Vendor credentials are fetched from Secret Manager after billing WIF authentication. The billing
catalog publishes only `{base,reach,observability}` Stripe price identifiers to a new numeric version
of `hop-billing-price-ids`; runtime pins that version and never reads billing state.

## Verification

```sh
tofu -chdir=infra fmt -check -recursive
tofu -chdir=infra init -backend=false -input=false
tofu -chdir=infra validate
tofu -chdir=infra/bootstrap init -backend=false -input=false
tofu -chdir=infra/bootstrap validate
python3 tools/infra-authority-guard.py
bash tools/infra-authority-guard.test.sh
python3 tools/private-source-pin.py verify-lock --lock infra/private-source.lock
bash tools/private-source-pin.test.sh
```

Never run a local apply. A local plan against remote state is also avoided during cutover because it
can acquire the production lock and because a stale checkout turns missing source into deletion.
