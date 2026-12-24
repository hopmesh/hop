#!/usr/bin/env python3
"""Enforce billing and drift workflow authority during deploy cutover."""

from __future__ import annotations

import argparse
import hashlib
import re
from pathlib import Path

import yaml

BILLING = ".github/workflows/billing-catalog.yml"
BILLING_PUBLISH = ".github/workflows/billing-publish.yml"
# Both steps let `publish`, and only `publish`, follow the lock on main instead of main's tip.
BILLING_PIN_SHA256 = "52caa126f09bf21a32d662994f0fd9ca0c4cb8de63b3710c73a14797be614524"
BILLING_STALE_SHA256 = "ed0a71c37bea4beb582e1b176de816813fa2e98bf4bc0b2fa605c1d4e3393c2d"
BILLING_PUBLISH_DISPATCH_SHA256 = "7d82f49368dcbdabb3cf4d85fdd744fc57505082d922a0f99d535c258b9937b7"
DRIFT = ".github/workflows/infra-drift.yml"
BOOTSTRAP = ".github/workflows/bootstrap-apply.yml"
BOOTSTRAP_PROOF_SHA256 = "17bcf1cbf80e21485f3bbb3177a49200bd58d18437cefbfae27d5df6e54566cd"
DRIFT_PLAN_SHA256 = "8a566a62f3cae671b871cba4c8aee765368ab4e7b3d338349d1725629e11bf1b"


class UniqueKeyLoader(yaml.BaseLoader):
    """BaseLoader keeps the last of two equal keys. GitHub refuses such a workflow, so the last value
    could satisfy every pin here while the workflow never runs."""


def _unique_mapping(loader: yaml.BaseLoader, node: yaml.MappingNode, deep: bool = False) -> dict:
    seen: set[str] = set()
    for key_node, _ in node.value:
        key = str(loader.construct_object(key_node, deep=True))
        if key in seen:
            raise yaml.constructor.ConstructorError(None, None, f"duplicate key {key!r}", key_node.start_mark)
        seen.add(key)
    return yaml.BaseLoader.construct_mapping(loader, node, deep=deep)


UniqueKeyLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, _unique_mapping)


def load(path: Path) -> dict:
    try:
        value = yaml.load(path.read_text(encoding="utf-8"), Loader=UniqueKeyLoader)
    except (OSError, yaml.YAMLError) as error:
        raise ValueError(f"{path.name} is not valid YAML: {error}") from error
    if not isinstance(value, dict):
        raise ValueError(f"{path.name} must be a mapping")
    return value


def job_steps(job: dict) -> list[dict]:
    value = job.get("steps", [])
    return value if isinstance(value, list) else []


def step_by_name(job: dict, name: str) -> tuple[int, dict]:
    found = [(index, step) for index, step in enumerate(job_steps(job)) if step.get("name") == name]
    if len(found) != 1:
        raise ValueError(f"expected one {name!r} step, got {len(found)}")
    return found[0]


def common_errors(path: Path, doc: dict) -> list[str]:
    errors: list[str] = []
    text = path.read_text(encoding="utf-8")
    if "self-hosted" in text:
        errors.append(f"{path.name} may not use a self-hosted runner")
    if "BOOTSTRAP_TFVARS" in text:
        errors.append(f"{path.name} may not depend on BOOTSTRAP_TFVARS")
    if "secrets.STRIPE_API_KEY" in text or "secrets.RESEND_API_KEY" in text:
        errors.append(f"{path.name} may not read commercial GitHub secrets")
    for name, job in doc.get("jobs", {}).items():
        if job.get("continue-on-error", "false") not in (None, "false"):
            errors.append(f"{path.name} job {name} tolerates failure")
        for step in job_steps(job):
            if step.get("continue-on-error", "false") not in (None, "false"):
                errors.append(f"{path.name} step {step.get('name', step.get('id'))} tolerates failure")
    return errors


def check_billing(root: Path) -> list[str]:
    path = root / BILLING
    try:
        doc = load(path)
    except ValueError as error:
        return [str(error)]
    errors = common_errors(path, doc)
    triggers = doc.get("on", {})
    if not isinstance(triggers, dict) or set(triggers) != {"pull_request", "workflow_dispatch"}:
        errors.append("billing workflow must be PR-static and manual-dispatch only")
    if doc.get("permissions") != {"contents": "read", "id-token": "write"}:
        errors.append("billing workflow permissions drifted")
    # Dispatched runs share one group. A pull request's validation run gets its own, because a run
    # that arrives while another waits in a group replaces the waiting one.
    if doc.get("concurrency") != {
        "group": "${{ github.event_name == 'pull_request' && format('hop-billing-catalog-pr-{0}', github.run_id) || 'hop-billing-catalog' }}",
        "cancel-in-progress": "false",
    }:
        errors.append("billing workflow must serialize through price-id publication")
    jobs = doc.get("jobs", {})
    if set(jobs) != {"validate", "catalog"}:
        errors.append(f"billing jobs drifted: {sorted(jobs)}")
        return errors
    validate_text = yaml.safe_dump(jobs["validate"], sort_keys=False)
    if "secrets." in validate_text:
        errors.append("billing PR validation references a secret")
    catalog = jobs["catalog"]
    if catalog.get("environment") != "component-sync":
        errors.append("billing deploy must use the protected component-sync environment")
    condition = catalog.get("if", "")
    for required in (
        "github.event_name == 'workflow_dispatch'",
        "github.repository == 'hopmesh/hop'",
        "github.ref == 'refs/heads/main'",
        "inputs.confirm == 'deploy billing from hop main'",
        # billing-publish.yml dispatches with the workflow token. That token may ask for publish only.
        "(inputs.operation == 'publish' || github.actor != 'github-actions[bot]')",
    ):
        if required not in condition:
            errors.append(f"billing eligibility missing: {required}")
    if "||" in condition.replace("(inputs.operation == 'publish' || github.actor != 'github-actions[bot]')", ""):
        errors.append("billing eligibility may not offer an alternative to its required terms")
    if "vars." in condition or "secrets." in condition:
        errors.append("missing billing configuration must fail inside the job")
    workflow_text = path.read_text(encoding="utf-8")
    if "HOP_SYNC_TOKEN" in workflow_text:
        errors.append("billing workflow retains the broad organization PAT")
    if "secretmanager.googleapis.com" in workflow_text or "curl " in workflow_text:
        errors.append("billing workflow downloads or writes API JSON through curl")
    inputs = triggers.get("workflow_dispatch", {}).get("inputs", {})
    operation = inputs.get("operation", {})
    if operation.get("options") != ["plan", "apply", "publish"]:
        errors.append("billing workflow operations must be plan, apply, publish")
    for key in catalog.get("env", {}):
        if "stripe" in key.lower() or "resend" in key.lower() or "tf_var" in key.lower():
            errors.append(f"billing catalog job env must not define vendor credentials: {key}")
    try:
        public_index, public = step_by_name(catalog, "Check out canonical hop main")
        pin_index, pin = step_by_name(catalog, "Validate and read private source pin")
        token_index, token = step_by_name(catalog, "Create read-only private source token")
        inputs_index, inputs_step = step_by_name(catalog, "Require canonical deployment inputs")
        checkout_index, checkout = step_by_name(catalog, "Check out exact private billing source")
        verify_index, _ = step_by_name(catalog, "Verify exact private checkout")
        credentials_index, credentials = step_by_name(catalog, "Load vendor credentials from Secret Manager without logging")
        plan_index, plan = step_by_name(catalog, "Create saved private billing plan")
        policy_index, policy = step_by_name(catalog, "Refuse billing deletion or replacement")
        publish_plan_index, publish_plan = step_by_name(catalog, "Prove the pinned billing root matches applied state without vendor calls")
        stale_index, stale = step_by_name(catalog, "Refuse a superseded billing apply")
        apply_index, apply = step_by_name(catalog, "Apply the saved private billing plan")
        publish_index, publish = step_by_name(catalog, "Publish one validated billing price id version")
        order = [public_index, pin_index, token_index, inputs_index, checkout_index, verify_index, credentials_index, plan_index, policy_index, publish_plan_index, stale_index, apply_index, publish_index]
        if order != sorted(order):
            errors.append("billing workflow order drifted")
        inputs_text = inputs_step.get("run", "")
        if '"$OPERATION" = publish' not in inputs_text:
            errors.append("billing canonical inputs check must accept publish operation")
        if public.get("with", {}).get("ref") != "${{ github.sha }}" or catalog.get("env", {}).get("EXPECTED_SHA") != "${{ github.sha }}":
            errors.append("billing workflow does not pin the reviewed dispatch SHA")
        pin_text = pin.get("run", "")
        for required in ('git rev-parse HEAD)" = "$EXPECTED_SHA', '"$EXPECTED_SHA" = "$(git ls-remote origin refs/heads/main'):
            if required not in pin_text:
                errors.append(f"billing initial main check missing: {required}")
        if hashlib.sha256(pin_text.encode("utf-8")).hexdigest() != BILLING_PIN_SHA256:
            errors.append("billing initial main check differs from the reviewed text: only publish may follow the lock")
        # Both main checks branch on OPERATION. Each reads it from the dispatch input in its own
        # environment, which nothing an earlier step writes to GITHUB_ENV can replace.
        if catalog.get("env", {}).get("OPERATION") != "${{ inputs.operation }}":
            errors.append("billing operation must come from the dispatch input")
        operation_env = {"OPERATION": "${{ inputs.operation }}"}
        if set(pin) != {"id", "name", "working-directory", "env", "run"} or set(stale) != {"name", "if", "working-directory", "env", "run"}:
            errors.append("billing main checks may not define their own shell or other keys")
        if pin.get("env") != operation_env or stale.get("env") != operation_env:
            errors.append("billing main checks must read the operation from the dispatch input and nothing else")
        if token.get("uses") != "actions/create-github-app-token@bcd2ba49218906704ab6c1aa796996da409d3eb1" or token.get("with") != {
            "app-id": "${{ secrets.HOP_SYNC_APP_ID }}", "private-key": "${{ secrets.HOP_SYNC_APP_PRIVATE_KEY }}",
            "owner": "hopmesh", "repositories": "platform", "permission-contents": "read",
        }:
            errors.append("billing private source token is not immutable repository-scoped read-only")
        expected_checkout = {
            "repository": "${{ steps.pin.outputs.repository }}", "ref": "${{ steps.pin.outputs.commit }}",
            "token": "${{ steps.private-source-token.outputs.token }}", "path": "private",
            "fetch-depth": "1", "persist-credentials": "false",
        }
        if checkout.get("with") != expected_checkout:
            errors.append("billing private checkout is not exact and credential-minimal")
        if credentials.get("if") != "env.OPERATION != 'publish'":
            errors.append("billing vendor credentials loader must skip publish operation")
        credentials_text = credentials.get("run", "")
        if credentials_text.count("gcloud secrets versions access latest") != 1 or "detailed" in credentials_text or "curl " in credentials_text:
            errors.append("billing vendor credential loader drifted")
        catalog_secrets = re.findall(r"^\s*fetch_secret\s+([^\s]+)\s+([^\s]+)\s*$", credentials_text, re.MULTILINE)
        if catalog_secrets != [("stripe-catalog-api-key", "TF_VAR_stripe_api_key"), ("resend-catalog-api-key", "TF_VAR_resend_api_key")]:
            errors.append("billing vendor credential loader must read only the two catalog secrets")
        if plan.get("if") != "env.OPERATION != 'publish'":
            errors.append("billing plan step must skip publish operation")
        if policy.get("if") != "env.OPERATION != 'publish'":
            errors.append("billing plan policy step must skip publish operation")
        plan_text = plan.get("run", "")
        if "-out=tfplan" not in plan_text or "tofu show -json tfplan" not in plan_text or 'billing-plan.log" 2>&1' not in plan_text or "detailed output withheld" not in plan_text:
            errors.append("billing workflow does not privately inspect one saved plan")
        if publish_plan.get("if") != "env.OPERATION == 'publish'":
            errors.append("billing publish plan step condition drifted")
        if publish_plan.get("working-directory") != "private/infra/billing":
            errors.append("billing publish plan step must run in private/infra/billing")
        expected_publish_env = {
            "TF_VAR_stripe_api_key": "offline-publish-no-vendor-access",
            "TF_VAR_resend_api_key": "offline-publish-no-vendor-access",
        }
        if publish_plan.get("env") != expected_publish_env:
            errors.append("billing publish plan step must define exact step-scoped placeholder vendor keys")
        publish_plan_text = publish_plan.get("run", "")
        if "GITHUB_ENV" in publish_plan_text:
            errors.append("billing publish plan step must not export placeholder vendor keys to GITHUB_ENV")
        if "-refresh=false" not in publish_plan_text:
            errors.append("billing publish plan must use -refresh=false")
        if "-detailed-exitcode" not in publish_plan_text:
            errors.append("billing publish plan must use -detailed-exitcode")
        if 'plan_rc" -eq 2' not in publish_plan_text or "pinned billing root differs from applied state" not in publish_plan_text:
            errors.append("billing publish plan must reject state diff with exit code 2")
        if 'plan_rc" -ne 0' not in publish_plan_text:
            errors.append("billing publish plan must require exit code 0")
        if "tofu output -json price_ids > /tmp/price-ids-raw.json" not in publish_plan_text:
            errors.append("billing publish plan must write raw price ids output")
        if 'echo "read=true" >> "$GITHUB_OUTPUT"' not in publish_plan_text:
            errors.append("billing publish plan must set read=true step output")
        stale_text = stale.get("run", "")
        if stale.get("if") != "inputs.operation == 'apply' || inputs.operation == 'publish'" or 'git rev-parse HEAD)" = "$EXPECTED_SHA' not in stale_text or '"$tip" = "$EXPECTED_SHA"' not in stale_text:
            errors.append("billing apply and publish must be rejected when hop main is superseded")
        if hashlib.sha256(stale_text.encode("utf-8")).hexdigest() != BILLING_STALE_SHA256:
            errors.append("billing supersession check differs from the reviewed text: only publish may follow the lock")
        apply_text = apply.get("run", "")
        if "tofu apply" not in apply_text or "tfplan" not in apply_text or "billing-apply.log" not in apply_text or "detailed output withheld" not in apply_text:
            errors.append("billing apply does not privately consume the saved plan")
        if apply.get("if") != "env.OPERATION == 'apply'":
            errors.append("billing apply condition drifted")
        publish_text = publish.get("run", "")
        expected_publish_condition = "steps.apply.outputs.applied == 'true' || steps.publish.outputs.read == 'true'"
        if publish.get("if") != expected_publish_condition or "gcloud secrets versions add hop-billing-price-ids" not in publish_text or 'payload["private_source_sha"]' not in publish_text:
            errors.append("billing price id version is not coupled to successful apply or publish and private source")
        publisher_steps = [s for s in job_steps(catalog) if "gcloud secrets versions add hop-billing-price-ids" in s.get("run", "")]
        if len(publisher_steps) != 1:
            errors.append("billing workflow must have exactly one shared publisher step")
        for required in (
            '{"base", "reach", "observability"}.issubset(value)',
            'payload = {key: value[key] for key in ("base", "reach", "observability")}',
        ):
            if required not in publish_text:
                errors.append(f"billing price publication missing exact key contract: {required}")
    except ValueError as error:
        errors.append(str(error))
    return errors


def check_billing_publish(root: Path) -> list[str]:
    """The dispatcher on main may start the offline publish and nothing else."""
    path = root / BILLING_PUBLISH
    try:
        doc = load(path)
    except ValueError as error:
        return [str(error)]
    errors = common_errors(path, doc)
    if set(doc) != {"name", "on", "permissions", "jobs"}:
        errors.append(f"billing publish dispatcher top-level keys drifted: {sorted(doc)}")
    # The lock, and the three files a running publish is bound to: a change to any of them on main
    # has to start a new publish, because it stops the one that is running.
    expected_triggers = {"push": {"branches": ["main"], "paths": [
        "infra/private-source.lock", "tools/private-source-pin.py", BILLING, BILLING_PUBLISH,
    ]}}
    if doc.get("on") != expected_triggers:
        errors.append("billing publish dispatcher must run only for a change to the pin or to a publish input on main")
    if doc.get("permissions") != {}:
        errors.append("billing publish dispatcher must start with no token permission")
    text = path.read_text(encoding="utf-8")
    if "secrets" in text:
        errors.append("billing publish dispatcher may not read a secret")
    if text.count("${{") != 1:
        errors.append("billing publish dispatcher may hold one expression, the workflow token")
    if doc.get("name") != "Billing publish after a pin move":
        errors.append("billing publish dispatcher name drifted")
    jobs = doc.get("jobs", {})
    if not isinstance(jobs, dict) or set(jobs) != {"dispatch"}:
        errors.append(f"billing publish dispatcher jobs drifted: {sorted(jobs) if isinstance(jobs, dict) else jobs}")
        return errors
    job = jobs["dispatch"]
    if not isinstance(job, dict) or set(job) != {"name", "if", "runs-on", "permissions", "steps"}:
        errors.append("billing publish dispatcher job keys drifted")
        return errors
    if job.get("if") != "github.repository == 'hopmesh/hop' && github.ref == 'refs/heads/main'":
        errors.append("billing publish dispatcher must run only for hopmesh/hop main")
    if job.get("name") != "Dispatch the offline price id publish from main":
        errors.append("billing publish dispatcher job name drifted")
    if job.get("runs-on") != "ubuntu-latest":
        errors.append("billing publish dispatcher must use the hosted Linux runner")
    if job.get("permissions") != {"actions": "write"}:
        errors.append("billing publish dispatcher token may only write actions")
    steps = job_steps(job)
    if len(steps) != 1 or not isinstance(steps[0], dict):
        errors.append("billing publish dispatcher must have exactly one step")
        return errors
    step = steps[0]
    if set(step) != {"name", "env", "run"} or step.get("env") != {"GH_TOKEN": "${{ github.token }}"}:
        errors.append("billing publish dispatcher step may use the workflow token and nothing else")
    if step.get("name") != "Dispatch billing-catalog.yml publish on main":
        errors.append("billing publish dispatcher step name drifted")
    if hashlib.sha256(str(step.get("run", "")).encode("utf-8")).hexdigest() != BILLING_PUBLISH_DISPATCH_SHA256:
        errors.append("billing publish dispatcher may only dispatch billing-catalog.yml publish on main")
    return errors


def check_drift(root: Path) -> list[str]:
    path = root / DRIFT
    try:
        doc = load(path)
    except ValueError as error:
        return [str(error)]
    errors = common_errors(path, doc)
    triggers = doc.get("on", {})
    if not isinstance(triggers, dict) or set(triggers) != {"pull_request", "schedule", "workflow_dispatch"}:
        errors.append("drift workflow trigger set drifted")
    if doc.get("permissions") != {"contents": "read", "id-token": "write"}:
        errors.append("drift workflow permissions drifted")
    jobs = doc.get("jobs", {})
    if set(jobs) != {"validate", "runtime"}:
        errors.append(f"drift jobs drifted: {sorted(jobs)}")
        return errors
    runtime = jobs["runtime"]
    if runtime.get("environment") != "release":
        errors.append("drift must use the protected release environment")
    drift_env = runtime.get("env", {})
    if drift_env.get("DRIFT_WIF_PROVIDER") != "${{ vars.GCP_DRIFT_WIF_PROVIDER }}" or drift_env.get("DRIFT_SERVICE_ACCOUNT") != "${{ vars.GCP_DRIFT_SERVICE_ACCOUNT }}":
        errors.append("drift job does not use the dedicated repository variables")
    condition = runtime.get("if", "")
    for required in (
        "github.event_name != 'pull_request'",
        "github.repository == 'hopmesh/hop'",
        "github.ref == 'refs/heads/main'",
    ):
        if required not in condition:
            errors.append(f"drift eligibility missing: {required}")
    text = path.read_text(encoding="utf-8")
    for forbidden in (
        "tofu apply", "terraform apply", "BOOTSTRAP_WIF_PROVIDER", "BOOTSTRAP_SERVICE_ACCOUNT",
        "infra/bootstrap", "gcloud ", "curl ", "kubectl ", "gh api", "gh workflow",
    ):
        if forbidden in text:
            errors.append(f"drift workflow contains forbidden mutation or admin surface: {forbidden}")
    runtime_text = yaml.safe_dump(runtime, sort_keys=False)
    if re.findall(r"\bsecrets\b[^\s}]*", runtime_text) != ["secrets.ALERT_EMAIL"]:
        errors.append("drift runtime job may read the alert address secret and no other")
    try:
        auth_index, auth = step_by_name(runtime, "Authenticate read-only drift identity")
        restore_index, restore = step_by_name(runtime, "Restore non-secret applied runtime inputs")
        plan_index, plan = step_by_name(runtime, "Fail on runtime drift without disclosing private build detail")
        if [auth_index, restore_index, plan_index] != sorted([auth_index, restore_index, plan_index]):
            errors.append("drift auth, state input, and plan order drifted")
        auth_with = auth.get("with", {})
        if auth_with.get("workload_identity_provider") != "${{ env.DRIFT_WIF_PROVIDER }}" or auth_with.get("service_account") != "${{ env.DRIFT_SERVICE_ACCOUNT }}":
            errors.append("drift does not authenticate the dedicated read-only identity")
        restore_text = restore.get("run", "")
        if "tofu output -json drift_inputs" not in restore_text or "TF_VAR_" not in restore_text:
            errors.append("drift does not restore the applied non-secret runtime inputs")
        if "value if isinstance(value, str) else json.dumps(value" not in restore_text:
            errors.append("drift does not restore string inputs without JSON quoting")
        if drift_env.get("ALERT_EMAIL") != "${{ secrets.ALERT_EMAIL }}" or '"alert_email": "ALERT_EMAIL"' not in restore_text:
            errors.append("drift does not forward the alert email")
        address_index, address = step_by_name(runtime, "Require the alert address")
        if address_index > plan_index or '[ -z "${ALERT_EMAIL//[[:space:]]/}" ]' not in address.get("run", ""):
            errors.append("drift does not require the alert address before it plans")
        if "if" in address or "continue-on-error" in address:
            errors.append("drift alert address preflight must run unconditionally without tolerating failure")
        plan_text = plan.get("run", "")
        if not re.search(r"(?m)^set \+e\n(?:.*\n)*?tofu plan .*?\n(?:.*\n)*?rc=\$\?\nset -e$", plan_text):
            errors.append("drift must capture the plan exit code with errexit disabled")
        normalized = plan_text.replace('>"', '>').replace('"', '')
        for required in ("-json -detailed-exitcode -lock=false -out=drift.tfplan", ">$RUNNER_TEMP/runtime-drift.log", "tofu show -json drift.tfplan", "runtime infrastructure drift detected", "detailed output withheld"):
            if required not in normalized:
                errors.append(f"drift plan check missing: {required}")
        if hashlib.sha256(plan_text.encode("utf-8")).hexdigest() != DRIFT_PLAN_SHA256:
            errors.append("drift plan step differs from the reviewed output allowlist")
    except ValueError as error:
        errors.append(str(error))
    return errors



def check_bootstrap(root: Path) -> list[str]:
    path = root / BOOTSTRAP
    try:
        doc = load(path)
    except ValueError as error:
        return [str(error)]
    errors = common_errors(path, doc)
    triggers = doc.get("on", {})
    if not isinstance(triggers, dict) or set(triggers) != {"pull_request", "workflow_dispatch"}:
        errors.append("bootstrap workflow must be PR-static and manual-dispatch only")
    if doc.get("permissions") != {"contents": "read", "id-token": "write"}:
        errors.append("bootstrap workflow permissions drifted")
    if doc.get("concurrency", {}).get("cancel-in-progress") != "false":
        errors.append("bootstrap workflow must serialize authority changes")
    jobs = doc.get("jobs", {})
    if set(jobs) != {"validate", "bootstrap"}:
        errors.append(f"bootstrap jobs drifted: {sorted(jobs)}")
        return errors
    validate_text = yaml.safe_dump(jobs["validate"], sort_keys=False)
    if "secrets." in validate_text:
        errors.append("bootstrap PR validation references a secret")
    job = jobs["bootstrap"]
    if job.get("environment") != "release":
        errors.append("bootstrap apply must use the protected release environment")
    condition = job.get("if", "")
    for required in (
        "github.event_name == 'workflow_dispatch'",
        "github.repository == 'hopmesh/hop'",
        "github.ref == 'refs/heads/main'",
        "inputs.ancestor_review == 'owner verified no inherited non-owner auth or secret grants'",
        "inputs.confirm == 'bootstrap hopmesh/hop main'",
        "inputs.confirm == 'rollback hop authority to platform'",
    ):
        if required not in condition:
            errors.append(f"bootstrap eligibility missing: {required}")
    text = path.read_text(encoding="utf-8")
    for forbidden in ("BOOTSTRAP_TFVARS", "secrets.HOP_SYNC_TOKEN"):
        if forbidden in text:
            errors.append(f"bootstrap workflow contains forbidden authority input: {forbidden}")
    checkout_steps = [step for step in job_steps(job) if step.get("uses", "").startswith("actions/checkout@")]
    if len(checkout_steps) != 1 or checkout_steps[0].get("with", {}).get("ref") != "${{ github.sha }}" or job.get("env", {}).get("EXPECTED_SHA") != "${{ github.sha }}":
        errors.append("bootstrap workflow does not pin the reviewed dispatch SHA")
    try:
        initial_index, initial = step_by_name(job, "Require canonical main and every non-secret input")
        _, materialize = step_by_name(job, "Materialize reviewed non-secret bootstrap inputs")
        permission_index, permission = step_by_name(job, "Validate drift custom-role permissions")
        plan_index, plan = step_by_name(job, "Create and inspect one saved bootstrap plan")
        policy_index, policy = step_by_name(job, "Refuse unrelated bootstrap actions")
        stale_index, stale = step_by_name(job, "Refuse a superseded bootstrap apply")
        apply_index, apply = step_by_name(job, "Apply the saved bootstrap plan")
        proof_index, proof = step_by_name(job, "Prove final or rollback authority state")
        order = [initial_index, permission_index, plan_index, policy_index, stale_index, apply_index, proof_index]
        if order != sorted(order):
            errors.append("bootstrap source, permission preflight, plan, policy, supersession, apply, and proof order drifted")
        initial_text = initial.get("run", "")
        for required in ('git rev-parse HEAD)" = "$EXPECTED_SHA', '"$EXPECTED_SHA" = "$(git ls-remote origin refs/heads/main'):
            if required not in initial_text:
                errors.append(f"bootstrap initial main check missing: {required}")
        permission_text = permission.get("run", "")
        for required in ("gcloud iam list-testable-permissions", 'customRolesSupportLevel") != "NOT_SUPPORTED"', "drift custom role has unsupported permissions"):
            if permission_text.count(required) != 1:
                errors.append(f"bootstrap drift permission preflight missing: {required}")
        materialize_text = materialize.get("run", "")
        if 'phase=hop' not in materialize_text or 'if [ "$OPERATION" = rollback ]; then phase=handoff; fi' not in materialize_text:
            errors.append("bootstrap workflow does not map operations to the closed authority phases")
        if materialize_text.count('github_repository        = "hopmesh/hop"') != 1:
            errors.append("bootstrap workflow does not pin the canonical repository input")
        if "-out=tfplan" not in plan.get("run", "") or "tofu show -json tfplan" not in plan.get("run", ""):
            errors.append("bootstrap workflow does not inspect one saved plan")
        policy_text = policy.get("run", "")
        for required in (
            'previous = item.get("previous_address")',
            'previous == "google_storage_bucket_iam_member.deploy_billing_state_reader" and actions == ("delete",)',
            'normal_mutable = {',
            'normal_replacements = {',
            'cleanup_replacements = {',
            'rollback_creates = {',
            'cleanup_retry_actions = {("create", "delete"), ("delete", "create")}',
            'if operation == "rollback":',
            'address in rollback_creates and actions == ("create",)',
            'address in normal_replacements and actions in {("create",), ("create", "delete")}',
            'actions == ("delete",) and address in normal_deletes',
            'actions == ("create", "delete") and address in normal_replacements',
            'actions == ("forget",) and address == "google_service_account.build"',
            'raise SystemExit(f"bootstrap plan contains unapproved actions: {bad}")',
        ):
            if policy_text.count(required) != 1:
                errors.append(f"bootstrap plan policy missing exact guard: {required}")
        if policy_text.count("address in cleanup_replacements and actions in cleanup_retry_actions") != 2:
            errors.append("bootstrap cleanup retry is not admitted in both apply and rollback")
        def embedded_set(name):
            match = re.search(rf"(?ms)^\s*{re.escape(name)}\s*=\s*(?:rollback_creates\s*\|\s*)?\{{(.*?)^\s*\}}", policy_text)
            return set(re.findall(r'"([^"]+)"', match.group(1))) if match else None
        expected_sets = {
            "normal_mutable": {
                "google_iam_workload_identity_pool_provider.github",
                "google_service_account_iam_member.deploy_runtime_wif",
                "google_service_account_iam_member.bootstrap_apply_wif",
                "google_service_account_iam_member.billing_catalog_wif_main",
                "google_service_account.infra_drift",
                "google_project_iam_custom_role.infra_drift",
                "terraform_data.remove_legacy_iam_bindings",
                "google_service_account_iam_member.infra_drift_wif",
                "google_project_iam_member.infra_drift_viewer",
                "google_storage_bucket_iam_member.infra_drift_state_reader",
                "google_secret_manager_secret_iam_member.infra_drift_price_ids_accessor",
                "google_secret_manager_secret_iam_member.infra_drift_price_ids_viewer",
                "google_secret_manager_secret.billing_price_ids",
                "google_secret_manager_secret_iam_member.billing_catalog_price_ids_writer",
                "google_secret_manager_secret.stripe_catalog_api_key",
                "google_secret_manager_secret.resend_catalog_api_key",
                "google_secret_manager_secret_iam_member.billing_catalog_stripe_catalog_api_key_reader",
                "google_secret_manager_secret_iam_member.billing_catalog_resend_catalog_api_key_reader",
                "google_secret_manager_secret_iam_member.deploy_billing_price_ids_accessor",
                "google_secret_manager_secret_iam_member.deploy_billing_price_ids_viewer",
            },
            "normal_replacements": {
                "google_service_account_iam_member.deploy_runtime_wif",
                "google_service_account_iam_member.bootstrap_apply_wif",
                "google_service_account_iam_member.billing_catalog_wif_main",
                "google_service_account_iam_member.infra_drift_wif",
            },
            "cleanup_replacements": {
                "terraform_data.remove_legacy_iam_bindings",
            },
            "rollback_creates": {
                "google_service_account_iam_member.deploy_runtime_wif_platform_rollback[0]",
                "google_service_account_iam_member.bootstrap_apply_wif_platform_rollback[0]",
                "google_service_account_iam_member.billing_catalog_wif_platform_rollback[0]",
                "google_storage_bucket_iam_member.deploy_billing_state_reader[0]",
            },
            "normal_deletes": {
                "google_storage_bucket_iam_member.deploy_billing_state_reader",
                "google_secret_manager_secret_iam_member.billing_catalog_stripe_api_key_reader",
                "google_secret_manager_secret_iam_member.billing_catalog_resend_api_key_reader",
            },
        }
        for name, expected in expected_sets.items():
            if embedded_set(name) != expected:
                errors.append(f"bootstrap plan {name} address set drifted")
        stale_text = stale.get("run", "")
        if stale.get("if") != "env.OPERATION == 'apply' || env.OPERATION == 'rollback'" or 'git rev-parse HEAD)" = "$EXPECTED_SHA' not in stale_text or '"$tip" = "$EXPECTED_SHA"' not in stale_text:
            errors.append("bootstrap apply is not rejected when hop main is superseded")
        if "tofu apply" not in apply.get("run", "") or "tfplan" not in apply.get("run", ""):
            errors.append("bootstrap apply does not consume the saved plan")
        if apply.get("if") != "env.OPERATION == 'apply' || env.OPERATION == 'rollback'":
            errors.append("bootstrap apply operation gate drifted")
        proof_text = proof.get("run", "")
        if hashlib.sha256(proof_text.encode()).hexdigest() != BOOTSTRAP_PROOF_SHA256:
            errors.append("bootstrap whole-policy proof source drifted")
        required_counts = {
            '"attribute.workflow": "assertion.workflow_ref"': 1,
            'binding.get("condition") not in (None, {})': 3,
            'workflow("hopmesh/hop", "runtime-deploy.yml")': 1,
            'workflow("hopmesh/platform", "handoff-deploy-authority.yml")': 1,
            "gcloud projects get-iam-policy": 1,
            "gcloud iam roles list": 1,
            "gcloud iam service-accounts list": 1,
            "gcloud secrets get-iam-policy": 1,
            "gcloud storage buckets get-iam-policy": 1,
            'raise SystemExit("project IAM contains a federated principal")': 1,
            'raise SystemExit("project IAM grants a custom role with secret version data access")': 1,
            'raise SystemExit("project IAM binds an organization-defined custom role")': 1,
            'raise SystemExit("project IAM binds an unresolved project custom role")': 1,
            "expected_sa_policies = {": 1,
            'raise SystemExit(f"{label} complete service-account IAM policy drifted")': 1,
            'raise SystemExit("project breakglass owner drifted")': 1,
            "expected_project_policy = {": 1,
            'raise SystemExit("complete project IAM policy drifted")': 1,
            'raise SystemExit("retired Cloud Build deploy identity is not disabled")': 1,
            "expected_secrets = {": 1,
            "expected_bucket_policy = {": 1,
            'raise SystemExit("complete state bucket IAM policy drifted")': 1,
            '"jwksJson" in oidc': 1,
        }
        for required, expected_count in required_counts.items():
            if proof_text.count(required) != expected_count:
                errors.append(f"bootstrap live authority proof missing exact check: {required}")
    except ValueError as error:
        errors.append(str(error))
    return errors
def check(root: Path) -> list[str]:
    errors = check_billing(root) + check_billing_publish(root) + check_drift(root) + check_bootstrap(root)
    for retired in ("resend-domain.yml", "canary-selfhosted-docker.yml"):
        if (root / ".github/workflows" / retired).exists():
            errors.append(f"retired duplicate workflow returned: {retired}")
    return errors


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=Path, default=Path("."))
    args = parser.parse_args()
    errors = check(args.root.resolve())
    for error in errors:
        print(f"ERROR: {error}")
    if errors:
        return 1
    print("secondary deployment authority guard passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
