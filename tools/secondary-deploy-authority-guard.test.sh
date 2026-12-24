#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$ROOT" <<'PY'
import importlib.util
import json
import pathlib
import re
import subprocess
import tempfile
import sys

root = pathlib.Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("guard", root / "tools/secondary-deploy-authority-guard.py")
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)
sources = {name: (root / ".github/workflows" / name).read_text() for name in ("billing-catalog.yml", "billing-publish.yml", "infra-drift.yml", "bootstrap-apply.yml")}
passed = 0


def expect(label, file=None, old=None, new=None, first=False):
    global passed
    with tempfile.TemporaryDirectory() as directory:
        repo = pathlib.Path(directory)
        workflows = repo / ".github/workflows"
        workflows.mkdir(parents=True)
        for name, text in sources.items():
            (workflows / name).write_text(text)
        if file:
            path = workflows / file
            text = path.read_text()
            count = text.count(old)
            if count < 1 or (not first and count != 1):
                raise AssertionError(f"{label}: mutation target count {count}")
            path.write_text(text.replace(old, new, 1))
        errors = guard.check(repo)
        if file is None:
            if errors:
                raise AssertionError(f"clean workflows failed: {errors}")
        elif not errors:
            raise AssertionError(f"guard accepted hostile case: {label}")
        passed += 1
        print(f"ok   [{label}]")


expect("clean secondary workflows")
expect("billing cannot run on schedule", "billing-catalog.yml", "  workflow_dispatch:", "  schedule:\n    - cron: '* * * * *'\n  workflow_dispatch:")
expect("billing cannot read Stripe GitHub secret", "billing-catalog.yml", "token: ${{ steps.private-source-token.outputs.token }}", "token: ${{ secrets.STRIPE_API_KEY }}")
expect("billing PR validation cannot read a secret", "billing-catalog.yml", "name: Billing deployment authority validation", "name: Billing deployment authority validation\n    env:\n      TOKEN: ${{ secrets.HOP_SYNC_APP_PRIVATE_KEY }}")
expect("billing checkout cannot use main", "billing-catalog.yml", "ref: ${{ steps.pin.outputs.commit }}", "ref: main")
expect("billing token must stay read-only", "billing-catalog.yml", "permission-contents: read", "permission-contents: write")
expect("billing apply must use saved plan", "billing-catalog.yml", "tofu apply -input=false -auto-approve -no-color tfplan", "tofu apply -input=false -auto-approve -no-color")
expect("price publication must follow apply or publish", "billing-catalog.yml", "if: steps.apply.outputs.applied == 'true' || steps.publish.outputs.read == 'true'", "if: always()")
expect("published prices require private source SHA", "billing-catalog.yml", 'payload["private_source_sha"] = sys.argv[3]', 'payload["other"] = sys.argv[3]')
expect("billing cannot read runtime Stripe secret", "billing-catalog.yml", "fetch_secret stripe-catalog-api-key TF_VAR_stripe_api_key", "fetch_secret stripe-api-key TF_VAR_stripe_api_key")
expect("billing cannot read runtime Resend secret", "billing-catalog.yml", "fetch_secret resend-catalog-api-key TF_VAR_resend_api_key", "fetch_secret hop-resend-apikey TF_VAR_resend_api_key")
expect("billing cannot fetch extra secret", "billing-catalog.yml", "fetch_secret resend-catalog-api-key TF_VAR_resend_api_key", "fetch_secret resend-catalog-api-key TF_VAR_resend_api_key\n          fetch_secret extra-secret TF_VAR_extra")
expect("published prices require base reach observability", "billing-catalog.yml", '{"base", "reach", "observability"}.issubset(value)', '{"base", "reach"}.issubset(value)')
expect("published prices cannot widen published keys", "billing-catalog.yml", 'payload = {key: value[key] for key in ("base", "reach", "observability")}', 'payload = dict(value)')
expect("billing cannot tolerate failure", "billing-catalog.yml", "name: Apply the saved private billing plan", "name: Apply the saved private billing plan\n        continue-on-error: true")
expect("billing requires component-sync environment", "billing-catalog.yml", "environment: component-sync", "environment: release")
expect("billing apply refuses superseded main", "billing-catalog.yml", "test \"$tip\" = \"$EXPECTED_SHA\"", "test \"$tip\" != \"\"")
expect("billing plan output remains withheld", "billing-catalog.yml", 'billing-plan.log" 2>&1', 'billing-plan.log"', first=True)
expect("billing operations must be exact", "billing-catalog.yml", "options: [plan, apply, publish]", "options: [plan, apply]")
expect("billing canonical inputs check must accept publish", "billing-catalog.yml", '-o "$OPERATION" = publish', "")
expect("billing catalog job env must not define vendor credentials", "billing-catalog.yml", "      OPERATION: ${{ inputs.operation }}\n      EXPECTED_SHA", "      OPERATION: ${{ inputs.operation }}\n      TF_VAR_stripe_api_key: offline-publish-no-vendor-access\n      EXPECTED_SHA")
expect("billing vendor credentials loader must skip publish", "billing-catalog.yml", "if: env.OPERATION != 'publish'", "if: always()", first=True)
expect("billing plan must skip publish", "billing-catalog.yml", "name: Create saved private billing plan\n        if: env.OPERATION != 'publish'", "name: Create saved private billing plan")
expect("billing policy must skip publish", "billing-catalog.yml", "name: Refuse billing deletion or replacement\n        if: env.OPERATION != 'publish'", "name: Refuse billing deletion or replacement")
expect("billing publish plan must use exact condition", "billing-catalog.yml", "if: env.OPERATION == 'publish'", "if: always()")
expect("billing publish plan must run in private billing root", "billing-catalog.yml", "working-directory: private/infra/billing\n        env:\n          TF_VAR_stripe_api_key: offline-publish-no-vendor-access", "working-directory: public\n        env:\n          TF_VAR_stripe_api_key: offline-publish-no-vendor-access")
expect("billing publish plan requires step-scoped placeholder keys", "billing-catalog.yml", "TF_VAR_stripe_api_key: offline-publish-no-vendor-access", "TF_VAR_stripe_api_key: custom-key")
expect("billing publish plan must not export to GITHUB_ENV", "billing-catalog.yml", 'echo "read=true" >> "$GITHUB_OUTPUT"', 'echo "read=true" >> "$GITHUB_OUTPUT"\n          echo "TF_VAR_stripe_api_key=bad" >> "$GITHUB_ENV"')
expect("billing publish plan must use refresh false", "billing-catalog.yml", "tofu plan -refresh=false", "tofu plan -refresh=true")
expect("billing publish plan must use detailed exit code", "billing-catalog.yml", "-detailed-exitcode -out=tfplan", "-out=tfplan")
expect("billing publish plan must reject state diff with exit code 2", "billing-catalog.yml", "pinned billing root differs from applied state", "differs")
expect("billing publish plan must require exit code 0", "billing-catalog.yml", '[ "$plan_rc" -ne 0 ]', '[ "$plan_rc" -eq 99 ]')
expect("billing publish plan must write raw price ids", "billing-catalog.yml", "tofu output -json price_ids > /tmp/price-ids-raw.json 2>\"$RUNNER_TEMP/billing-output.log\" || {\n            echo \"::error::private billing price output failed; detailed output withheld\"\n            exit 1\n          }\n          echo \"read=true\"", "echo \"read=true\"")
expect("billing publish plan must set step output", "billing-catalog.yml", 'echo "read=true" >> "$GITHUB_OUTPUT"', 'echo "done=true" >> "$GITHUB_OUTPUT"')
expect("billing apply and publish refuse superseded main", "billing-catalog.yml", "if: inputs.operation == 'apply' || inputs.operation == 'publish'", "if: inputs.operation == 'apply'")
expect("billing supersession check cannot follow the job environment", "billing-catalog.yml", "if: inputs.operation == 'apply' || inputs.operation == 'publish'", "if: env.OPERATION == 'apply' || env.OPERATION == 'publish'")
expect("billing workflow must have exactly one shared publisher step", "billing-catalog.yml", "name: Report plan-only result", "name: Second publisher\n        run: gcloud secrets versions add hop-billing-price-ids\n      - name: Report plan-only result")
expect("billing apply cannot start behind main", "billing-catalog.yml", 'if [ "$OPERATION" = publish ]; then', 'if [ "$OPERATION" != plan ]; then', first=True)
expect("billing publish start must check main", "billing-catalog.yml", ".github/workflows/billing-catalog.yml\n          else", ".github/workflows/billing-catalog.yml || true\n          else")
expect("billing publish start must name its inputs", "billing-catalog.yml", ' \\\n              --unchanged tools/private-source-pin.py --unchanged .github/workflows/billing-catalog.yml\n', "\n")
expect("billing start check cannot be edited", "billing-catalog.yml", 'fi\n          python3 tools/private-source-pin.py verify-lock', 'fi\n          OPERATION=publish\n          python3 tools/private-source-pin.py verify-lock')
expect("billing start check cannot replace the operation", "billing-catalog.yml", "name: Validate and read private source pin\n        working-directory: public\n        env:\n          OPERATION: ${{ inputs.operation }}", "name: Validate and read private source pin\n        working-directory: public\n        env:\n          OPERATION: publish")
expect("billing start check must read the operation itself", "billing-catalog.yml", "name: Validate and read private source pin\n        working-directory: public\n        env:\n          OPERATION: ${{ inputs.operation }}\n", "name: Validate and read private source pin\n        working-directory: public\n")
expect("billing end check cannot replace the operation", "billing-catalog.yml", "if: inputs.operation == 'apply' || inputs.operation == 'publish'\n        working-directory: public\n        env:\n          OPERATION: ${{ inputs.operation }}", "if: inputs.operation == 'apply' || inputs.operation == 'publish'\n        working-directory: public\n        env:\n          OPERATION: ${{ env.OPERATION }}")
expect("billing end check must read the operation itself", "billing-catalog.yml", "if: inputs.operation == 'apply' || inputs.operation == 'publish'\n        working-directory: public\n        env:\n          OPERATION: ${{ inputs.operation }}\n", "if: inputs.operation == 'apply' || inputs.operation == 'publish'\n        working-directory: public\n")
expect("billing end check cannot change shell", "billing-catalog.yml", "if: inputs.operation == 'apply' || inputs.operation == 'publish'\n        working-directory: public", "if: inputs.operation == 'apply' || inputs.operation == 'publish'\n        shell: bash --noprofile --norc {0}\n        working-directory: public")
expect("billing operation must come from the dispatch input", "billing-catalog.yml", "      OPERATION: ${{ inputs.operation }}\n      EXPECTED_SHA", "      OPERATION: publish\n      EXPECTED_SHA")
expect("billing workflow token may only publish", "billing-catalog.yml", " &&\n      (inputs.operation == 'publish' || github.actor != 'github-actions[bot]')", "")
expect("billing workflow token clause cannot be widened", "billing-catalog.yml", "(inputs.operation == 'publish' || github.actor != 'github-actions[bot]')", "(inputs.operation != 'plan' || github.actor != 'github-actions[bot]')")
expect("billing eligibility cannot gain an alternative", "billing-catalog.yml", "(inputs.operation == 'publish' || github.actor != 'github-actions[bot]')", "(inputs.operation == 'publish' || github.actor != 'github-actions[bot]') || inputs.confirm == 'x'")
expect("billing pull request runs cannot share the publish group", "billing-catalog.yml", "group: ${{ github.event_name == 'pull_request' && format('hop-billing-catalog-pr-{0}', github.run_id) || 'hop-billing-catalog' }}", "group: hop-billing-catalog")
expect("billing dispatched runs cannot leave the shared group", "billing-catalog.yml", "|| 'hop-billing-catalog' }}", "|| format('hop-billing-catalog-{0}', github.run_id) }}")
expect("billing workflow cannot repeat a key", "billing-catalog.yml", "    environment: component-sync", "    environment: release\n    environment: component-sync")
expect("billing publish end must check main", "billing-catalog.yml", ".github/workflows/billing-catalog.yml || {", ".github/workflows/billing-catalog.yml || true || {")
expect("billing publish end must name its inputs", "billing-catalog.yml", ' \\\n              --unchanged tools/private-source-pin.py --unchanged .github/workflows/billing-catalog.yml || {', " || {")
expect("billing publish end cannot ignore the check", "billing-catalog.yml", 'echo "::error::billing publish refused: main could not be read or no longer carries what this run read"\n              exit 1', 'echo "::error::billing publish refused: main could not be read or no longer carries what this run read"')
expect("billing apply end cannot use the publish branch", "billing-catalog.yml", 'fi\n\n      - id: apply', 'fi || true\n\n      - id: apply')

expect("billing dispatcher cannot ask for apply", "billing-publish.yml", "-f operation=publish", "-f operation=apply")
expect("billing dispatcher cannot ask for plan", "billing-publish.yml", "-f operation=publish", "-f operation=plan")
expect("billing dispatcher cannot start another workflow", "billing-publish.yml", "gh workflow run billing-catalog.yml", "gh workflow run bootstrap-apply.yml")
expect("billing dispatcher cannot target another ref", "billing-publish.yml", "--ref main", "--ref release")
expect("billing dispatcher cannot target another repository", "billing-publish.yml", "--repo hopmesh/hop", "--repo hopmesh/platform")
expect("billing dispatcher cannot run on schedule", "billing-publish.yml", "on:\n  push:", "on:\n  schedule:\n    - cron: '0 * * * *'\n  push:")
expect("billing dispatcher cannot run by hand", "billing-publish.yml", "on:\n  push:", "on:\n  workflow_dispatch:\n  push:")
expect("billing dispatcher cannot run on every push", "billing-publish.yml", "    paths:\n      - infra/private-source.lock\n      - tools/private-source-pin.py\n      - .github/workflows/billing-catalog.yml\n      - .github/workflows/billing-publish.yml\n", "")
expect("billing dispatcher must run when the pin tool changes", "billing-publish.yml", "      - tools/private-source-pin.py\n", "")
expect("billing dispatcher must run when the billing workflow changes", "billing-publish.yml", "      - .github/workflows/billing-catalog.yml\n", "")
expect("billing dispatcher cannot repeat a key", "billing-publish.yml", "    runs-on: ubuntu-latest", "    runs-on: macos-latest\n    runs-on: ubuntu-latest")
expect("billing dispatcher step name is literal", "billing-publish.yml", "      - name: Dispatch billing-catalog.yml publish on main", "      - name: Dispatch ${{ secrets['HOP_SYNC_APP_PRIVATE_KEY'] }}")
expect("billing dispatcher job name is literal", "billing-publish.yml", "    name: Dispatch the offline price id publish from main", "    name: Dispatch ${{ github.event.head_commit.message }}")
expect("billing dispatcher name is literal", "billing-publish.yml", "name: Billing publish after a pin move", "name: Billing publish ${{ github.run_id }}")
expect("billing dispatcher cannot watch another path", "billing-publish.yml", "      - infra/private-source.lock\n", "      - infra/private-source.lock\n      - docs/**\n")
expect("billing dispatcher cannot run for another branch", "billing-publish.yml", "branches: [main]", "branches: [main, 'release/**']")
expect("billing dispatcher cannot run on a pull request", "billing-publish.yml", "  push:\n    branches: [main]", "  pull_request_target:\n    branches: [main]")
expect("billing dispatcher cannot widen the workflow token", "billing-publish.yml", "permissions: {}", "permissions: write-all")
expect("billing dispatcher cannot write contents", "billing-publish.yml", "      actions: write", "      actions: write\n      contents: write")
expect("billing dispatcher cannot read a secret", "billing-publish.yml", "GH_TOKEN: ${{ github.token }}", "GH_TOKEN: ${{ secrets.HOP_SYNC_APP_PRIVATE_KEY }}")
expect("billing dispatcher cannot use an environment", "billing-publish.yml", "    runs-on: ubuntu-latest", "    runs-on: ubuntu-latest\n    environment: component-sync")
expect("billing dispatcher cannot run outside hopmesh/hop", "billing-publish.yml", "github.repository == 'hopmesh/hop' && ", "")
expect("billing dispatcher cannot add a step", "billing-publish.yml", "    steps:\n", "    steps:\n      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1\n")
expect("billing dispatcher cannot add a job", "billing-publish.yml", "jobs:\n", "jobs:\n  other:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo other\n")
expect("billing dispatcher cannot tolerate failure", "billing-publish.yml", "      - name: Dispatch billing-catalog.yml publish on main", "      - name: Dispatch billing-catalog.yml publish on main\n        continue-on-error: true")
expect("billing dispatcher cannot set workflow env", "billing-publish.yml", "permissions: {}\n", "permissions: {}\n\nenv:\n  GH_REPO: hopmesh/platform\n")
expect("billing dispatcher cannot use a self-hosted runner", "billing-publish.yml", "    runs-on: ubuntu-latest", "    runs-on: [self-hosted]")

expect("drift cannot use bootstrap authority", "infra-drift.yml", "DRIFT_SERVICE_ACCOUNT: ${{ vars.GCP_DRIFT_SERVICE_ACCOUNT }}", "BOOTSTRAP_SERVICE_ACCOUNT: ${{ vars.GCP_BOOTSTRAP_SERVICE_ACCOUNT }}")
expect("drift cannot apply", "infra-drift.yml", "tofu plan -input=false", "tofu apply -input=false")
expect("drift cannot run on PR", "infra-drift.yml", "github.event_name != 'pull_request'", "github.event_name == 'pull_request'")
expect("drift cannot use self-hosted", "infra-drift.yml", "runs-on: ubuntu-latest", "runs-on: [self-hosted, macOS]", first=True)
expect("drift must keep detailed exit code", "infra-drift.yml", "-detailed-exitcode -lock=false", "-lock=false")
expect("drift requires release environment", "infra-drift.yml", "environment: release", "environment: component-sync")
expect("drift cannot invoke gcloud mutations", "infra-drift.yml", 'echo "runtime infrastructure matches applied configuration"', 'gcloud projects add-iam-policy-binding "$PROJECT_ID"')
expect("drift restores applied inputs", "infra-drift.yml", "tofu output -json drift_inputs", "tofu output -json other")
expect("drift failure output remains withheld", "infra-drift.yml", "detailed output withheld", 'cat "$RUNNER_TEMP/runtime-drift.log"')
expect("drift restores raw strings", "infra-drift.yml", "value if isinstance(value, str) else json.dumps(value", "json.dumps(value")
expect("drift captures plan exit code", "infra-drift.yml", "set +e\n          tofu plan", "tofu plan")
expect("drift forwards alert address", "infra-drift.yml", '"alert_email": "ALERT_EMAIL"', '"alert_email": ""')
expect("drift alert address stays a secret", "infra-drift.yml", "ALERT_EMAIL: ${{ secrets.ALERT_EMAIL }}", "ALERT_EMAIL: ${{ vars.ALERT_EMAIL }}")
expect("drift may read no second secret", "infra-drift.yml", "EXPECTED_SHA: ${{ github.sha }}", "EXPECTED_SHA: ${{ github.sha }}\n      TOKEN: ${{ secrets.HOP_SYNC_APP_ID }}")
expect("drift may not take every secret", "infra-drift.yml", "EXPECTED_SHA: ${{ github.sha }}", "EXPECTED_SHA: ${{ github.sha }}\n      TOKEN: ${{ toJSON(secrets) }}")
expect("drift requires the alert address", "infra-drift.yml", '[ -z "${ALERT_EMAIL//[[:space:]]/}" ]', "false")
expect("drift alert preflight cannot skip", "infra-drift.yml", "      - name: Require the alert address\n", "      - name: Require the alert address\n        if: false\n")
expect("drift alert preflight cannot tolerate failure", "infra-drift.yml", "      - name: Require the alert address\n", "      - name: Require the alert address\n        continue-on-error: false\n")
expect("drift rejects printing attribute values", "infra-drift.yml", 'print(f"  {path} ({kind})")', 'print(path, kind, change["after"])')
expect("drift rejects raw summary", "infra-drift.yml", 'print(f"drift plan error: address={address} class={category} http={http} permission={permission}")', 'print(diagnostic.get("summary"))')
expect("drift rejects raw detail", "infra-drift.yml", 'print(f"drift plan error: address={address} class={category} http={http} permission={permission}")', 'print(diagnostic.get("detail"))')
expect("drift rejects printing plan log", "infra-drift.yml", 'echo "::error::runtime infrastructure drift check failed; detailed output withheld"', 'cat "$RUNNER_TEMP/runtime-drift.log"')
expect("drift requires JSON plan", "infra-drift.yml", "-no-color -json -detailed-exitcode", "-no-color -detailed-exitcode")

drift_doc = guard.load(root / ".github/workflows/infra-drift.yml")
restore_run = guard.step_by_name(drift_doc["jobs"]["runtime"], "Restore non-secret applied runtime inputs")[1]["run"]
restore_match = re.search(r"(?ms)<<'PY'\n(.*?)\n\s*PY", restore_run)
assert restore_match
with tempfile.TemporaryDirectory() as directory:
    temp = pathlib.Path(directory)
    keys = ("relay_image", "example_image", "accountd_image", "console_image",
            "deployment_source_sha", "private_source_sha", "billing_price_ids_version",
            "deployment_environment", "relay_identity_version", "example_identity_version")
    inputs = temp / "inputs.json"
    output = temp / "env"
    inputs.write_text(json.dumps({key: "raw-string" for key in keys}))
    import os
    names = ("PROJECT_ID DEPLOYMENT_ENVIRONMENT RELAY_IDENTITY_VERSION EXAMPLE_IDENTITY_VERSION "
             "RELAYS_ENABLED CLOUD_RUN_INGRESS MAX_INSTANCES_PER_REGION RELAY_REGION_ALLOWLIST ALERT_EMAIL").split()
    env = dict(os.environ, **{name: "raw-string" for name in names})
    env["RELAY_REGION_ALLOWLIST"] = '[ "us-central1" ]'
    subprocess.run([sys.executable, "-c", restore_match.group(1), str(inputs), str(output)], env=env, check=True)
    rows = output.read_text().splitlines()
    assert 'TF_VAR_region_allowlist=["us-central1"]' in rows
    assert all(row.endswith("=raw-string") for row in rows if not row.startswith("TF_VAR_region_allowlist="))
    for name in names:
        for char in ("\n", "\r"):
            output.unlink(missing_ok=True)
            result = subprocess.run([sys.executable, "-c", restore_match.group(1), str(inputs), str(output)],
                                    env=dict(env, **{name: "bad" + char + "INJECTED=value"}), capture_output=True)
            assert result.returncode != 0 and not output.exists(), name
    for key in keys:
        for char in ("\n", "\r"):
            output.unlink(missing_ok=True)
            values = {name: "raw-string" for name in keys}
            values[key] = "bad" + char + "INJECTED=value"
            inputs.write_text(json.dumps(values))
            result = subprocess.run([sys.executable, "-c", restore_match.group(1), str(inputs), str(output)],
                                    env=env, capture_output=True)
            assert result.returncode != 0 and not output.exists(), key
passed += 1
print("ok   [drift input strings are written without quotes]")

address_run = guard.step_by_name(drift_doc["jobs"]["runtime"], "Require the alert address")[1]["run"]
for relays, address, accepted in (("true", "configured", True), ("true", "", False), ("true", " \t", False), ("false", "configured", True), ("false", "", False), ("false", " \t", False)):
    result = subprocess.run(["bash", "-c", address_run], capture_output=True, text=True,
                            env=dict(os.environ, RELAYS_ENABLED=relays, ALERT_EMAIL=address))
    assert (result.returncode == 0) == accepted, (relays, accepted, result.stdout)
    assert accepted or result.stdout == "::error::the ALERT_EMAIL secret is not set\n", result.stdout
passed += 1
print("ok   [drift requires a nonblank alert secret with relays on or off]")

plan_run = guard.step_by_name(drift_doc["jobs"]["runtime"], "Fail on runtime drift without disclosing private build detail")[1]["run"]


def diagnostic(summary, detail="", address=None):
    return json.dumps({"type": "diagnostic", "diagnostic": {
        "severity": "error", "summary": summary, "detail": detail, "address": address,
    }})


ONE_UPDATE = {"resource_changes": [{"address": "example.changed", "change": {"actions": ["update"]}}]}


def run_plan(script, rc, lines, plan, config):
    with tempfile.TemporaryDirectory() as directory:
        temp = pathlib.Path(directory)
        (temp / "events").write_text("\n".join(lines) + "\n")
        (temp / "plan").write_text(json.dumps(plan))
        (temp / "main.tf").write_text(config)
        tofu = temp / "tofu"
        tofu.write_text('''#!/bin/bash
if [ "$1" = plan ]; then
  for flag in -json -detailed-exitcode -lock=false -out=drift.tfplan; do
    case " $* " in *" $flag "*) ;; *) exit 99 ;; esac
  done
  while IFS= read -r line; do printf '%s\\n' "$line"; done < "$RUNNER_TEMP/events"
  exit "$FAKE_RC"
fi
printf '%s\\n' "$(<"$RUNNER_TEMP/plan")"
''')
        tofu.chmod(0o755)
        return subprocess.run(["bash", "-e", "-c", script], cwd=temp,
                              env=dict(os.environ, PATH=f"{temp}:{os.environ['PATH']}",
                                       RUNNER_TEMP=str(temp), FAKE_RC=str(rc)),
                              capture_output=True, text=True)


def plan_case(label, rc, lines, expected, script=plan_run, forbidden=(), plan=ONE_UPDATE, config=""):
    global passed
    result = run_plan(script, rc, lines, plan, config)
    output = result.stdout + result.stderr
    assert result.returncode == (1 if rc == 2 else rc), (label, result.returncode, output)
    assert result.stdout.splitlines() == expected, (label, output)
    assert not result.stderr, (label, result.stderr)
    assert all(value not in output for value in forbidden), (label, output)
    passed += 1
    print(f"ok   [{label}]")


failure = "::error::runtime infrastructure drift check failed; detailed output withheld"
permission_event = diagnostic("Error 403: denied", "Permission 'storage.objects.get' denied", 'module.runtime.google_bucket.data["a"]')
permission_line = 'drift plan error: address=module.runtime.google_bucket.data["a"] class=permission http=403 permission=storage.objects.get'
not_found = diagnostic("Error 404: missing", "NOT_FOUND")
validation = diagnostic("Unsupported argument", "Invalid configuration")
secret = "FAKE_SECRET_drift_abcdef"
digest = "sha256:deadbeefcafed00d"
sensitive = diagnostic(f"Failure {secret}", f"image {digest}", "invalid address")
plan_case("drift exit 0", 0, [], ["runtime infrastructure matches applied configuration"])
plan_case("drift exit 2", 2, [], ["example.changed: update", "::error::runtime infrastructure drift detected"])
detected = "::error::runtime infrastructure drift detected"


def service_plan(before, after, unknown=None):
    return {"resource_changes": [
        {"address": "example.same", "change": {"actions": ["no-op"], "before": {"image": secret}, "after": {"image": secret}}},
        {"address": "example.service", "change": {"actions": ["update"], "before": before, "after": after, "after_unknown": unknown or {}}},
    ]}


# The real difference found on 2026-12-22: Cloud Run stored the Cloud SQL annotation as a volume and a mount.
public_config = '''annotations = { "run.googleapis.com/cloudsql-instances" = var.db }
template containers volumes cloud_sql_instance instances volume_mounts mount_path labels cpu uri name value env
env { name = "HOP_CONSOLE_BASE" }
'''
cloud_sql = service_plan(
    {"etag": digest, "template": [{"annotations": None, "volumes": [{"name": "cloudsql", "secret": [], "cloud_sql_instance": [{"instances": [secret]}]}],
     "containers": [{"image": digest, "name": "", "volume_mounts": [{"name": "cloudsql", "mount_path": "/" + secret, "sub_path": ""}]}]}]},
    {"etag": digest, "template": [{"annotations": {"run.googleapis.com/cloudsql-instances": secret}, "volumes": [],
     "containers": [{"image": digest, "name": None, "volume_mounts": []}]}]},
)
cloud_sql_lines = [
    "example.service: update",
    '  template[0].annotations["run.googleapis.com/cloudsql-instances"] (added)',
    "  template[0].containers[0].volume_mounts[0].mount_path (removed)",
    "  template[0].containers[0].volume_mounts[0].name (removed)",
    "  template[0].volumes[0].cloud_sql_instance[0].instances[0] (removed)",
    "  template[0].volumes[0].name (removed)",
    detected,
]
plan_case("drift names the Cloud SQL paths", 2, [], cloud_sql_lines, plan=cloud_sql, config=public_config, forbidden=(secret, digest))


def env(*pairs):
    return {"template": [{"containers": [{"env": [{"name": name, "value": value} for name, value in pairs]}]}]}


plan_case(
    "drift matches env entries by name and withholds an unknown name", 2, [],
    ["example.service: update", "  template[0].containers[0].env[1].name (added)", "  template[0].containers[0].env[1].value (added)",
     "  template[0].containers[0].env[HOP_CONSOLE_BASE].value (changed)", detected],
    plan=service_plan(env(("OTHER", "same"), ("HOP_CONSOLE_BASE", "old-value")), env(("HOP_CONSOLE_BASE", "new-value"), (secret, digest), ("OTHER", "same"))),
    config=public_config, forbidden=(secret, digest, "old-value", "new-value", "OTHER"),
)
plan_case(
    "drift withholds a map key the public files do not have", 2, [],
    ["example.service: update", "  labels.cpu (changed)", "  labels[name withheld] (added)", detected],
    plan=service_plan({"labels": {"cpu": "1"}}, {"labels": {"cpu": "2", secret: digest}}), config=public_config, forbidden=(secret, digest),
)
private_key = "private_label"
long_key = "long_private_key_" * 30
plan_case(
    "drift withholds lowercase private map keys and allows public words", 2, [],
    ["example.service: update", "  labels.cpu (changed)", "  labels[name withheld] (added)", detected],
    plan=service_plan({"labels": {"cpu": "1"}}, {"labels": {"cpu": "2", private_key: digest, long_key: secret}}),
    config=public_config, forbidden=(private_key, long_key, secret, digest),
)
plan_case(
    "drift names a value only known after apply", 2, [], ["example.service: update", "  uri (known after apply)", detected],
    plan=service_plan({"uri": secret}, {}, {"uri": True}), config=public_config, forbidden=(secret,),
)
plan_case(
    "drift reports unknown scalar list elements by position", 2, [],
    ["example.service: update", "  instances[0] (known after apply)", detected],
    plan=service_plan({"instances": ["old", "same"]}, {"instances": [None, "same"]}, {"instances": [True, False]}),
    config=public_config,
)
plan_case(
    "drift suppresses removed descendants of an unknown block", 2, [],
    ["example.service: update", "  template[0].containers[0] (known after apply)", detected],
    plan=service_plan({"template": [{"containers": [{"name": "old", "value": "old"}]}]},
                      {"template": [{"containers": [{}]}]}, {"template": [{"containers": [True]}]}),
    config=public_config,
)
plan_case(
    "drift says when only a sensitivity mark differs", 2, [],
    ["example.service: update", "  no attribute differs, only what is marked sensitive", detected],
    plan={"resource_changes": [{"address": "example.service", "change": {
        "actions": ["update"], "before": {"labels": {"cpu": secret}}, "after": {"labels": {"cpu": secret}},
        "before_sensitive": {"labels": {"cpu": False}}, "after_sensitive": {"labels": {"cpu": True}},
    }}]}, config=public_config, forbidden=(secret,),
)
plan_case(
    "drift reports equal values and masks neutrally", 2, [],
    ["example.service: delete,create", "  no attribute path differs in the planned values", detected],
    plan={"resource_changes": [{"address": "example.service", "change": {
        "actions": ["delete", "create"], "before": {"labels": {"cpu": secret}}, "after": {"labels": {"cpu": secret}},
        "before_sensitive": {"labels": {"cpu": True}}, "after_sensitive": {"labels": {"cpu": True}},
    }}]}, config=public_config, forbidden=(secret,),
)
plan_case(
    "drift names an output that differs", 2, [], ["output.endpoint: update", detected],
    plan={"output_changes": {"endpoint": {"actions": ["update"], "before": secret, "after": digest}, "same": {"actions": ["no-op"]}}},
    forbidden=(secret, digest),
)
plan_case("drift permission diagnostic", 1, [permission_event], [permission_line, failure])
compute_resource = "projects/p/global/addresses/a"
compute_event = diagnostic("Error when reading or editing GlobalAddress", f"googleapi: Error 403: Required 'compute.globalAddresses.get' permission for '{compute_resource}', forbidden", "google_compute_global_address.lb")
plan_case("drift compute permission form", 1, [compute_event], ["drift plan error: address=google_compute_global_address.lb class=permission http=403 permission=compute.globalAddresses.get", failure], forbidden=(compute_resource,))
plan_case("drift missing resource", 1, [not_found], ["drift plan error: address=(none) class=not_found http=404 permission=-", failure])
plan_case("drift validation error", 1, [validation], ["drift plan error: address=(none) class=invalid_config http=- permission=-", failure])
plan_case("drift two diagnostics", 1, [permission_event, not_found], [permission_line, "drift plan error: address=(none) class=not_found http=404 permission=-", failure])
plan_case("drift malformed diagnostics", 1, ["{", "[]", '{"type":"diagnostic","diagnostic":null}'], ["drift plan error: address=(none) class=other http=- permission=-", failure])
plan_case("drift secret and digest withheld", 1, [sensitive], ["drift plan error: address=(none) class=other http=- permission=-", failure], forbidden=(secret, digest))
plan_case("drift quota", 1, [diagnostic("Error 429", "RESOURCE_EXHAUSTED")], ["drift plan error: address=(none) class=quota http=429 permission=-", failure])
plan_case("drift auth", 1, [diagnostic("Error 401", "credential expired")], ["drift plan error: address=(none) class=auth http=401 permission=-", failure])
plan_case("drift invalid address and permission", 1, [diagnostic("Error 403", "Permission 'storage.objects.get1' denied", "x" * 201)], ["drift plan error: address=(none) class=permission http=403 permission=-", failure])

# Each protection above has to be load-bearing: remove it and its case must fail.
withheld_plan = service_plan({"labels": {"cpu": "1"}}, {"labels": {"cpu": "2", secret: digest}})
for label, script, expected, plan in (
    ("printing a value", plan_run.replace('print(f"  {path} ({kind})")', 'print(f"  {path} ({kind})", change["after"])'), cloud_sql_lines, cloud_sql),
    ("printing any map key", plan_run.replace('if name not in public:', 'if False:'),
     ["example.service: update", "  labels.cpu (changed)", "  labels[name withheld] (added)", detected], withheld_plan),
    ("printing any env name", plan_run.replace("if own and name in public else", "if own else"),
     ["example.service: update", "  template[0].containers[0].env[0].value (changed)", detected],
     service_plan(env((secret, "old-value")), env((secret, "new-value")))),
):
    assert script != plan_run, label
    try:
        plan_case(label, 2, [], expected, script=script, plan=plan, config=public_config, forbidden=(secret, digest))
    except AssertionError:
        passed += 1
        print(f"ok   [{label} is detected]")
    else:
        raise AssertionError(f"{label} escaped detection")

for label, script, lines, expected, forbidden in (
    ("permission mutation", plan_run.replace('category = "permission"', 'category = "other"', 1), [permission_event], [permission_line, failure], ()),
    ("secret mutation", plan_run.replace('print(f"drift plan error: address={address} class={category} http={http} permission={permission}")', 'print(diagnostic.get("summary")); print(diagnostic.get("detail"))'), [sensitive], ["drift plan error: address=(none) class=other http=- permission=-", failure], (secret, digest)),
):
    try:
        plan_case(label, 1, lines, expected, script=script, forbidden=forbidden)
    except AssertionError:
        passed += 1
        print(f"ok   [{label} is detected]")
    else:
        raise AssertionError(f"{label} escaped detection")

expect("bootstrap cannot use opaque tfvars", "bootstrap-apply.yml", "Materialize reviewed non-secret bootstrap inputs", "Materialize BOOTSTRAP_TFVARS inputs")
expect("bootstrap cannot target another repository", "bootstrap-apply.yml", "github_repository        = \"hopmesh/hop\"", "github_repository        = \"hopmesh/legacy\"")
expect("bootstrap checkout pins dispatch SHA", "bootstrap-apply.yml", "ref: ${{ github.sha }}", "ref: main")
expect("bootstrap validates custom role permissions before plan", "bootstrap-apply.yml", "gcloud iam list-testable-permissions", "echo skip permission validation")
expect("bootstrap apply must use saved plan", "bootstrap-apply.yml", "tofu apply -input=false -auto-approve -no-color tfplan", "tofu apply -input=false -auto-approve -no-color")
expect("bootstrap rollback phrase fixed", "bootstrap-apply.yml", "inputs.confirm == 'rollback hop authority to platform'", "inputs.confirm == 'rollback anywhere'")
expect("bootstrap ancestor review phrase fixed", "bootstrap-apply.yml", "inputs.ancestor_review == 'owner verified no inherited non-owner auth or secret grants'", "inputs.ancestor_review != ''")
expect("bootstrap plan rejects prior addresses", "bootstrap-apply.yml", 'previous = item.get("previous_address")', 'previous = None')
expect("bootstrap rollback actions phase-specific", "bootstrap-apply.yml", 'if operation == "rollback":\n                  if address == "google_iam_workload_identity_pool_provider.github"', 'if operation in {"rollback", "apply"}:\n                  if address == "google_iam_workload_identity_pool_provider.github"')
expect("bootstrap replacement address set exact", "bootstrap-apply.yml", "normal_replacements = {", 'normal_replacements = {\n              "google_service_account.infra_drift",')
expect("bootstrap mutable address set exact", "bootstrap-apply.yml", '"google_secret_manager_secret.stripe_catalog_api_key",', "")
expect("bootstrap deletes address set exact", "bootstrap-apply.yml", '"google_secret_manager_secret_iam_member.billing_catalog_stripe_api_key_reader",', "")
expect("bootstrap removed state accepts exact forget only", "bootstrap-apply.yml", 'address == "google_service_account.build"', 'address.startswith("google_service_account.")')
expect("bootstrap proof checks complete service account policies", "bootstrap-apply.yml", 'raise SystemExit(f"{label} complete service-account IAM policy drifted")', "pass")
expect("bootstrap proof checks workflow mapping", "bootstrap-apply.yml", '"attribute.workflow": "assertion.workflow_ref"', '"attribute.workflow": "assertion.actor"')
expect("bootstrap proof checks IAM conditions", "bootstrap-apply.yml", 'binding.get("condition") not in (None, {})', "False", first=True)
expect("bootstrap proof checks rollback storage", "bootstrap-apply.yml", "gcloud storage buckets get-iam-policy", "echo skip storage readback")
expect("bootstrap proof checks project IAM", "bootstrap-apply.yml", "gcloud projects get-iam-policy", "echo skip project IAM")
expect("bootstrap proof checks secret IAM", "bootstrap-apply.yml", "gcloud secrets get-iam-policy", "echo skip secret IAM")
expect("bootstrap apply refuses superseded main", "bootstrap-apply.yml", "test \"$tip\" = \"$EXPECTED_SHA\"", "test \"$tip\" != \"\"")
expect("bootstrap cannot use self-hosted", "bootstrap-apply.yml", "runs-on: ubuntu-latest", "runs-on: [self-hosted, macOS]", first=True)
expect("bootstrap requires release environment", "bootstrap-apply.yml", "environment: release", "environment: component-sync")

# Execute the embedded phase gate against the observed terminal plan shape and rollback boundaries.
bootstrap_doc = guard.load(root / ".github/workflows/bootstrap-apply.yml")
# Execute the credentialed preflight parser with supported and hostile permission catalogs.
permission_run = guard.step_by_name(bootstrap_doc["jobs"]["bootstrap"], "Validate drift custom-role permissions")[1]["run"]
permission_match = re.search(r"(?ms)<<'PY'\n(.*?)\n\s*PY", permission_run)
assert permission_match, "drift permission preflight heredoc not found"
permission_script = permission_match.group(1)
role_source = (root / "infra/bootstrap/ci_apply.tf").read_text(encoding="utf-8")
role_match = re.search(r'(?ms)resource "google_project_iam_custom_role" "infra_drift" \{(.*?)^\}', role_source)
permission_block = re.search(r'(?ms)^\s*permissions\s*=\s*\[(.*?)^\s*\]', role_match.group(1))
requested_permissions = sorted(set(re.findall(r'"([a-zA-Z0-9.]+)"', permission_block.group(1))))

def permission_case(label, payload, accepted):
    global passed
    with tempfile.TemporaryDirectory() as directory:
        fixture = pathlib.Path(directory) / "permissions.json"
        fixture.write_text(json.dumps(payload))
        result = subprocess.run([sys.executable, "-", str(fixture)], input=permission_script, text=True, capture_output=True, cwd=root)
        assert (result.returncode == 0) == accepted, f"{label}: {result.stderr}"
    passed += 1
    print(f"ok   [{label}]")

supported_catalog = [{"name": name} for name in requested_permissions]
permission_case("all drift permissions supported", supported_catalog, True)
permission_case("NOT_SUPPORTED drift permission rejected", [{**item, "customRolesSupportLevel": "NOT_SUPPORTED"} if item["name"] == requested_permissions[0] else item for item in supported_catalog], False)
permission_case("missing drift permission rejected", supported_catalog[1:], False)
permission_case("malformed permission catalog rejected", {"permissions": supported_catalog}, False)
with tempfile.TemporaryDirectory() as directory:
    work = pathlib.Path(directory)
    source_path = work / "infra/bootstrap/ci_apply.tf"
    source_path.parent.mkdir(parents=True)
    source_path.write_text(role_source.replace('"bigquery.datasets.get"', '"attacker.invalid"', 1))
    catalog_path = work / "permissions.json"
    catalog_path.write_text(json.dumps(supported_catalog))
    result = subprocess.run([sys.executable, "-", str(catalog_path)], input=permission_script, text=True, capture_output=True, cwd=work)
    assert result.returncode != 0 and "attacker.invalid" in result.stderr, result
passed += 1
print("ok   [injected unsupported drift permission rejected]")
policy_run = guard.step_by_name(bootstrap_doc["jobs"]["bootstrap"], "Refuse unrelated bootstrap actions")[1]["run"]
match = re.search(r"(?ms)<<'PY'\n(.*?)\n\s*PY", policy_run)
assert match, "bootstrap plan policy heredoc not found"
policy_script = match.group(1)

def phase_plan(label, operation, changes, accepted):
    global passed
    with tempfile.TemporaryDirectory() as directory:
        fixture = pathlib.Path(directory) / "plan.json"
        fixture.write_text(json.dumps({"resource_changes": changes}))
        result = subprocess.run([sys.executable, "-", str(fixture), operation], input=policy_script, text=True, capture_output=True)
        assert (result.returncode == 0) == accepted, f"{label}: {result.stderr}"
    passed += 1
    print(f"ok   [{label}]")

phase_plan("observed terminal cutover plan accepted", "apply", [
    {"address": "google_iam_workload_identity_pool_provider.github", "change": {"actions": ["update"]}},
    {"address": "google_project_iam_custom_role.infra_drift", "change": {"actions": ["create"]}},
    {"address": "google_service_account_iam_member.billing_catalog_wif_main", "change": {"actions": ["create", "delete"]}},
    {"address": "google_storage_bucket_iam_member.deploy_billing_state_reader[0]", "previous_address": "google_storage_bucket_iam_member.deploy_billing_state_reader", "change": {"actions": ["delete"]}},
], True)
phase_plan("tainted planned cleanup retry accepted", "apply", [
    {"address": "terraform_data.remove_legacy_iam_bindings", "change": {"actions": ["delete", "create"]}},
], True)
phase_plan("catalog keys addition and old reader deletion accepted", "apply", [
    {"address": "google_secret_manager_secret.stripe_catalog_api_key", "change": {"actions": ["create"]}},
    {"address": "google_secret_manager_secret.resend_catalog_api_key", "change": {"actions": ["create"]}},
    {"address": "google_secret_manager_secret_iam_member.billing_catalog_stripe_catalog_api_key_reader", "change": {"actions": ["create"]}},
    {"address": "google_secret_manager_secret_iam_member.billing_catalog_resend_catalog_api_key_reader", "change": {"actions": ["create"]}},
    {"address": "google_secret_manager_secret_iam_member.billing_catalog_stripe_api_key_reader", "change": {"actions": ["delete"]}},
    {"address": "google_secret_manager_secret_iam_member.billing_catalog_resend_api_key_reader", "change": {"actions": ["delete"]}},
], True)
phase_plan("re-creating removed runtime reader rejected", "apply", [
    {"address": "google_secret_manager_secret_iam_member.billing_catalog_stripe_api_key_reader", "change": {"actions": ["create"]}},
], False)
phase_plan("tainted planned cleanup retry accepted during rollback", "rollback", [
    {"address": "terraform_data.remove_legacy_iam_bindings", "change": {"actions": ["delete", "create"]}},
], True)
phase_plan("create-before-delete cleanup retry accepted", "apply", [
    {"address": "terraform_data.remove_legacy_iam_bindings", "change": {"actions": ["create", "delete"]}},
], True)
phase_plan("create-before-delete cleanup retry accepted during rollback", "rollback", [
    {"address": "terraform_data.remove_legacy_iam_bindings", "change": {"actions": ["create", "delete"]}},
], True)
phase_plan("rollback can resume exact Hop WIF bindings", "rollback", [
    {"address": "google_service_account_iam_member.bootstrap_apply_wif", "change": {"actions": ["create", "delete"]}},
    {"address": "google_service_account_iam_member.infra_drift_wif", "change": {"actions": ["create"]}},
], True)
phase_plan("drift WIF taint retry accepted", "apply", [
    {"address": "google_service_account_iam_member.infra_drift_wif", "change": {"actions": ["create", "delete"]}},
], True)
phase_plan("drift WIF taint retry accepted during rollback", "rollback", [
    {"address": "google_service_account_iam_member.infra_drift_wif", "change": {"actions": ["create", "delete"]}},
], True)
phase_plan("exact rollback authority plan accepted", "rollback", [
    {"address": "google_iam_workload_identity_pool_provider.github", "change": {"actions": ["update"]}},
    {"address": "google_service_account_iam_member.deploy_runtime_wif_platform_rollback[0]", "change": {"actions": ["create"]}},
    {"address": "google_service_account_iam_member.bootstrap_apply_wif_platform_rollback[0]", "change": {"actions": ["create"]}},
    {"address": "google_service_account_iam_member.billing_catalog_wif_platform_rollback[0]", "change": {"actions": ["create"]}},
    {"address": "google_storage_bucket_iam_member.deploy_billing_state_reader[0]", "change": {"actions": ["create"]}},
], True)
phase_plan("rollback cannot mutate price infrastructure", "rollback", [
    {"address": "google_secret_manager_secret.billing_price_ids", "change": {"actions": ["create"]}},
], False)
print(f"secondary deployment authority guard tests passed: {passed}")
PY
