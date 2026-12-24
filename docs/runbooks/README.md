# Operational runbooks

These runbooks capture the operational knowledge needed to run the Hop relay
fleet and its supporting infra (maintained in this repository under `infra/`; see
`infra/README.md`), so a second operator can act without reverse engineering the Terraform.

| Runbook | When you need it |
|---------|------------------|
| [relay-enable-disable.md](relay-enable-disable.md) | Turn the relay fleet on or off: the preconditions, alerting before the switch, planning and rollback. |
| [incident-response.md](incident-response.md) | A relay region is crash-looping, delivery is failing, or the fleet is misbehaving. |
| [quota-and-429.md](quota-and-429.md) | Regions return 429s, wake-churn, or you are tempted to raise `max_instances_per_region` (do not). |

Prerequisites shared by all runbooks:

- `gcloud` authenticated to project `hop-mesh` (`gcloud config set project hop-mesh`).
- OpenTofu `1.12.3` or newer (the version that wrote the GCS state).
- Access to the Terraform state bucket `gs://hop-mesh-tfstate`.
- The deploy path is this repository: a merge to `main` runs CI, and
  `.github/workflows/runtime-deploy.yml` deploys when CI has passed. Do not apply locally. A local
  apply from a checkout that is behind plans a partial destroy of everything in
  remote state that your files no longer declare. `infra/bootstrap` is applied
  only by dispatching `.github/workflows/bootstrap-apply.yml`, and the billing catalog
  only by `.github/workflows/billing-catalog.yml`. The bootstrap root is public and in this
  repository. The deploy builds the account and console images from the private
  `hopmesh/platform` repository, and the billing catalog's root comes from there too, both at the
  commit pinned in `infra/private-source.lock`.

Ground truth for what the fleet is doing right now:

```sh
curl -sN https://relay.hopme.sh/     # streaming relay activity log (see privacy note in incident-response)
```
