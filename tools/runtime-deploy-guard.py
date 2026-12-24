#!/usr/bin/env python3
"""Enforce the privileged runtime deployment workflow contract."""

from __future__ import annotations

import argparse
import ast
import hashlib
import re
import sys
from pathlib import Path

import yaml

WORKFLOW = ".github/workflows/runtime-deploy.yml"
PUBLIC_BUILD = "Build and push public relay and example images first"
TOKEN_GATE = "Create read-only private source token after public builds"
PRIVATE_CHECKOUT = "Check out pinned private source after public builds"
STAGE = "Verify and stage pinned commercial source"
PRIVATE_BUILD = "Build and push pinned account and console images"
PLAN = "Create saved runtime plan"
POLICY = "Refuse runtime deletion or replacement"
LIVE = "Read live runtime commits"
ORDER = "Refuse an out-of-order apply"
APPLY = "Apply the saved runtime plan"
READBACK = "Prove every live runtime came from these commits"
CANONICAL = "Verify exact canonical source"
PROBE = "Probe public runtime entry points"
RECORD = "Read the last applied images"
KEPT = "Check that unchanged services kept their revision"
DRAINED = "Check that replaced relay revisions have stopped"
PRICE = "Resolve the highest enabled billing price id version"
# The two steps that read live Cloud Run services take their locations from the saved plan. Cloud
# Run v2 does not support one list across every location: the "-" wildcard answers in part and
# names what it skipped under "unreachable", which is how the first deploy on this rail stopped.
PLAN_LOCATIONS = (
    "/tmp/runtime-plan.json",
    'resource.get("mode") == "managed" and resource.get("type") == "google_cloud_run_v2_service"',
    'plan.get("prior_state")',
    'plan.get("planned_values")',
    "/locations/{location}/services",
)
# The deploy job's whole condition with its spaces folded. Its parts are checked one by one below,
# for the message; this holds the rest, so nothing can be added to it either. `&& false` on the
# branch for a CI run would skip every deploy and leave the run green.
DEPLOY_IF = "bdab024d3f0a304958ac76888d9064f531a1273c0c71c6f9494c06c8c16ded26"
# Apply, and with it every step after it, runs on this value.
DEPLOY_OPERATION = "${{ github.event_name == 'workflow_run' && 'apply' || inputs.operation }}"
RUN_PINS = {
    CANONICAL: "5d145e6cea6718dd057e167a593e359d81354ec9931b9660f47e89b1ad65f909",
    LIVE: "4ede5cccce44ab09a0e3f793a9c1dff98a9763fbc12b52e9d62d4256f80cf611",
    ORDER: "2a4b24cc9cce83ce1158cd4e86f4f7c0c023c455eb398ac393134dab78607187",
    READBACK: "4db4fe1b1bacfb1640304f828527eabc8b10948b6d06e1395f97f1c09614d70f",
    PROBE: "6ad17d483d4bdec533050ba9db3e84810f73d79432e10c30fdcafac21c5cc820",
    RECORD: "f4faa8bb8bc12a544e190817f23dbd392e3c76c388e9a5e639c5422cd30c2857",
    PUBLIC_BUILD: "dbaebbe9152af52bb2bf32abf6e3b7c855ad6e421d5da2f8181d904ee26f45d6",
    KEPT: "153be22a2af441cc82a8235653717ba65e2a34f42bcaf5632358775d9c8cd171",
    DRAINED: "a395afd77704194df55ad1385f3f900f2bb9011399fb7730116428af12246596",
    PRICE: "e890b5b2a75528f8c340e21eeac037028e1cc6f4f6d76d18de8961bda3869909",
    APPLY: "c86a476110f1f6c4fd5330be974786ff5596c9acdc68d3541ca3d11b27dced46",
}


def load(path: Path) -> dict:
    try:
        value = yaml.load(path.read_text(encoding="utf-8"), Loader=yaml.BaseLoader)
    except (OSError, yaml.YAMLError) as error:
        raise ValueError(f"runtime workflow is not valid YAML: {error}") from error
    if not isinstance(value, dict):
        raise ValueError("runtime workflow must be a mapping")
    return value


def steps(job: dict) -> list[dict]:
    value = job.get("steps", [])
    return value if isinstance(value, list) else []


def named(items: list[dict], name: str) -> dict:
    found = [item for item in items if item.get("name") == name]
    if len(found) != 1:
        raise ValueError(f"expected one runtime step named {name!r}, got {len(found)}")
    return found[0]


def active_gating_run(step: dict, expected: str) -> bool:
    return (
        step.get("run") == expected
        and "if" not in step
        and step.get("continue-on-error", "false") in (None, "false")
    )


def check(root: Path) -> list[str]:
    errors: list[str] = []
    path = root / WORKFLOW
    try:
        doc = load(path)
    except ValueError as error:
        return [str(error)]
    triggers = doc.get("on", {})
    if not isinstance(triggers, dict) or set(triggers) != {"pull_request", "workflow_run", "workflow_dispatch"}:
        errors.append("runtime workflow triggers must be pull_request, workflow_run, and workflow_dispatch only")
    if "pull_request_target" in triggers:
        errors.append("runtime workflow may not use pull_request_target")
    workflow_run = triggers.get("workflow_run", {})
    if not isinstance(workflow_run, dict) or workflow_run.get("branches") != ["main"]:
        errors.append("runtime workflow_run must filter to main")
    if "concurrency" in doc:
        errors.append("runtime concurrency must not encompass validation-only runs")
    permissions = doc.get("permissions", {})
    if permissions != {"contents": "read", "id-token": "write"}:
        errors.append(f"runtime workflow permissions drifted: {permissions}")
    jobs = doc.get("jobs", {})
    if set(jobs) != {"validate", "deploy"}:
        errors.append(f"runtime workflow jobs drifted: {sorted(jobs)}")
        return errors
    validate = jobs["validate"]
    deploy = jobs["deploy"]
    if deploy.get("concurrency") != {"group": "hop-runtime-deploy", "cancel-in-progress": "false"}:
        errors.append("runtime deploy job must serialize in the hop-runtime-deploy group")
    if validate.get("runs-on") != "ubuntu-latest" or deploy.get("runs-on") != "ubuntu-latest":
        errors.append("runtime jobs must use GitHub-hosted ubuntu-latest")
    if deploy.get("environment") != "component-sync":
        errors.append("runtime deploy must use the protected component-sync environment")
    validate_text = yaml.safe_dump(validate, sort_keys=False)
    if "secrets." in validate_text or "id-token" in validate_text:
        errors.append("credential-free validation job references a secret or token")
    validate_steps = steps(validate)
    try:
        guard = named(validate_steps, "Validate canonical runtime workflow")
        self_test = named(validate_steps, "Self-test canonical runtime workflow guard")
        if not active_gating_run(guard, "python3 tools/runtime-deploy-guard.py"):
            errors.append("runtime guard is not an unconditional gating validation step")
        if not active_gating_run(self_test, "bash tools/runtime-deploy-guard.test.sh"):
            errors.append("runtime guard self-test is not an unconditional gating validation step")
    except ValueError as error:
        errors.append(str(error))

    condition = deploy.get("if", "")
    for required in (
        "github.event.workflow_run.conclusion == 'success'",
        "github.event.workflow_run.event == 'push'",
        "github.event.workflow_run.path == '.github/workflows/ci.yml'",
        "github.event.workflow_run.head_branch == 'main'",
        "github.event.workflow_run.head_repository.full_name == 'hopmesh/hop'",
        "github.repository == 'hopmesh/hop'",
        "github.ref == 'refs/heads/main'",
        "inputs.confirm == 'deploy hopmesh/hop main'",
    ):
        if required not in condition:
            errors.append(f"runtime deploy eligibility missing: {required}")
    if hashlib.sha256(" ".join(str(condition).split()).encode()).hexdigest() != DEPLOY_IF:
        errors.append("runtime deploy eligibility changed")
    if "vars." in condition or "secrets." in condition:
        errors.append("missing deploy configuration must fail inside the job, not skip the job")
    if deploy.get("continue-on-error", "false") not in (None, "false"):
        errors.append("runtime deploy job may not tolerate failure")
    job_env = deploy.get("env", {})
    if any("HOP_SYNC" in str(value) for value in job_env.values()):
        errors.append("private source credential is exposed at job scope")
    if job_env.get("DEPLOY_OPERATION") != DEPLOY_OPERATION:
        errors.append("runtime deploy operation must be apply for a CI run and the typed choice otherwise")

    deploy_steps = steps(deploy)
    names = [step.get("name") for step in deploy_steps]
    try:
        order = [names.index(name) for name in (
            PUBLIC_BUILD, TOKEN_GATE, PRIVATE_CHECKOUT, STAGE, PRIVATE_BUILD,
            PLAN, POLICY, LIVE, ORDER, APPLY, READBACK,
        )]
        if order != sorted(order):
            errors.append("runtime steps violate public-build-first and plan-before-apply order")
    except ValueError:
        missing = [name for name in (
            PUBLIC_BUILD, TOKEN_GATE, PRIVATE_CHECKOUT, STAGE, PRIVATE_BUILD,
            PLAN, POLICY, LIVE, ORDER, APPLY, READBACK,
        ) if name not in names]
        errors.append(f"runtime required steps missing: {', '.join(missing)}")
        return errors
    try:
        canonical = named(deploy_steps, CANONICAL)
    except ValueError as error:
        errors.append(str(error))
        return errors
    if "if" in canonical or canonical.get("continue-on-error", "false") not in (None, "false"):
        errors.append("canonical source verification must run without tolerating failure")
    if canonical.get("working-directory") != "public" or canonical.get("env") != {"EVENT_NAME": "${{ github.event_name }}"}:
        errors.append("canonical source verification environment drifted")
    trusted_step = named(deploy_steps, "Prove trusted event and required configuration")
    if "if" in trusted_step or "continue-on-error" in trusted_step:
        errors.append("runtime configuration preflight must run unconditionally without tolerating failure")
    trusted = trusted_step.get("run", "")
    if 'test "$UPSTREAM_WORKFLOW_PATH" = .github/workflows/ci.yml' not in trusted or deploy.get("env", {}).get("UPSTREAM_WORKFLOW_PATH") != "${{ github.event.workflow_run.path }}":
        errors.append("runtime job does not recheck the canonical upstream workflow path")

    public_step = named(deploy_steps, PUBLIC_BUILD)
    public = public_step.get("run", "")
    if "if" in public_step:
        errors.append("public image build must run unconditionally")
    token_step = named(deploy_steps, TOKEN_GATE)
    private = named(deploy_steps, PRIVATE_BUILD).get("run", "")
    public_commands = (
        'relay="$(build_push hop-relayd services/hop-relayd/Dockerfile /tmp/relay-push.log)"',
        'example="$(build_push hop-example services/hop-endpoint/Dockerfile /tmp/example-push.log)"',
    )
    private_commands = (
        'accountd="$(build_push hop-accountd services/hop-accountd/Dockerfile /tmp/accountd-push.log)"',
        'console="$(build_push hop-console apps/web/console/Dockerfile /tmp/console-push.log)"',
    )
    if any(public.count(command) != 1 for command in public_commands) or public.count("docker build --no-cache --pull") != 1:
        errors.append("public image step does not build exactly relay and example without cache")
    if "hop-accountd" in public or "hop-console" in public:
        errors.append("public image step includes commercial image names")
    if any(private.count(command) != 1 for command in private_commands) or private.count("docker build --no-cache --pull") != 1:
        errors.append("private image step does not build exactly accountd and console without cache")
    for required in ('>"${log%.log}-build.log" 2>&1', 'docker push "$tagged" >"$log" 2>&1', "detailed output withheld"):
        if required not in private:
            errors.append(f"private image logs are not withheld: {required}")
    if "| tee" in private or "cat " in private:
        errors.append("private image step can emit captured commercial build output")
    # Both image steps call build_push inside command substitution, which captures stdout.
    # An annotation written there never reaches the log: the step fails with no text.
    for label, step_text in (("public", public), ("private", private)):
        for line in step_text.splitlines():
            if "::error::" in line and not line.rstrip().endswith(">&2"):
                errors.append(f"{label} image step writes a failure line to captured stdout: {line.strip()}")
    if token_step.get("uses") != "actions/create-github-app-token@bcd2ba49218906704ab6c1aa796996da409d3eb1":
        errors.append("private source token action is not immutable")
    expected_token = {
        "app-id": "${{ secrets.HOP_SYNC_APP_ID }}",
        "private-key": "${{ secrets.HOP_SYNC_APP_PRIVATE_KEY }}",
        "owner": "hopmesh",
        "repositories": "platform",
        "permission-contents": "read",
    }
    if token_step.get("with") != expected_token:
        errors.append("private source token is not repository-scoped read-only")

    # A pinned script says what runs only while the default shell reads it: a step that names its
    # own shell, or a default set above it, can succeed without running a line of it. So no step
    # of the deploy job names a shell, and neither the workflow nor the job sets a default.
    if "defaults" in doc or "defaults" in deploy:
        errors.append("runtime deploy steps must run in the default shell: no workflow or deploy job defaults")
    for index, step in enumerate(deploy_steps):
        if "HOP_SYNC_APP" in yaml.safe_dump(step, sort_keys=False) and index != order[1]:
            errors.append("private source App credential is reachable outside its token-mint step")
        if step.get("continue-on-error", "false") not in (None, "false"):
            errors.append(f"runtime step tolerates failure: {step.get('name', step.get('id'))}")
        if "shell" in step:
            errors.append(f"runtime step names its own shell: {step.get('name', step.get('id'))}")
        # A step's own value would win over the job's in that step's condition: apply would be
        # skipped, and every step after it with it.
        if "DEPLOY_OPERATION" in (step.get("env") or {}):
            errors.append(f"runtime step sets its own deploy operation: {step.get('name', step.get('id'))}")
    checkout = named(deploy_steps, PRIVATE_CHECKOUT).get("with", {})
    expected_checkout = {
        "repository": "${{ steps.pin.outputs.repository }}",
        "ref": "${{ steps.pin.outputs.commit }}",
        "token": "${{ steps.private-source-token.outputs.token }}",
        "path": "private",
        "fetch-depth": "1",
        "persist-credentials": "false",
    }
    if checkout != expected_checkout:
        errors.append(f"private source checkout contract drifted: {checkout}")
    stage = named(deploy_steps, STAGE).get("run", "")
    for required in ("verify-checkout", "stage-commercial-source.py", "--pin", "--dest-pin", "--check"):
        if required not in stage:
            errors.append(f"private source staging missing: {required}")
    for log_name in ("private-checkout.log", "private-stage.log", "private-stage-check.log"):
        if f'>$RUNNER_TEMP/{log_name}' not in stage.replace('>"', '>').replace('"', ''):
            errors.append(f"private source staging output is not captured: {log_name}")
    if stage.count("2>&1") != 3 or stage.count("detailed output withheld") != 3 or "cat " in stage:
        errors.append("private source staging can disclose private paths or status")
    plan = named(deploy_steps, PLAN).get("run", "")
    policy = named(deploy_steps, POLICY).get("run", "")
    try:
        live = named(deploy_steps, LIVE)
        ordering = named(deploy_steps, ORDER)
    except ValueError as error:
        errors.append(str(error))
        return errors
    apply = named(deploy_steps, APPLY)
    if "tofu plan" not in plan or "-out=tfplan" not in plan or "tofu show -json tfplan" not in plan:
        errors.append("runtime workflow does not create and inspect one saved plan")
    if 'allowed = {(), ("no-op",), ("read",), ("create",), ("update",)}' not in policy:
        errors.append("runtime plan policy does not reject deletion and replacement")
    for required in (
        'target not in ("true", "false")',
        'planned = data.get("variables", {}).get("relays_enabled", {}).get("value")',
        'not (planned is (target == "true") or planned == target)',
        'actions == ("delete",) and address in deletes',
        '"previous_address" not in change and "deposed" not in change',
        '"importing" in detail or "importing" in change',
        'alert_addresses.issubset(addresses)',
    ):
        if required not in policy:
            errors.append(f"runtime switch deletion restriction missing: {required}")
    if job_env.get("ALERT_EMAIL") != "${{ secrets.ALERT_EMAIL }}":
        errors.append("runtime does not read the alert address from its secret")
    if '"alert_email": "ALERT_EMAIL"' not in named(deploy_steps, "Assemble immutable OpenTofu inputs").get("run", ""):
        errors.append("runtime does not forward the alert email")
    for step in (live, ordering):
        if step.get("if") != "env.DEPLOY_OPERATION == 'apply'":
            errors.append(f"runtime order step has wrong condition: {step.get('name')}")
        if step.get("continue-on-error", "false") not in (None, "false"):
            errors.append(f"runtime order step tolerates failure: {step.get('name')}")
        if "curl " in step.get("run", "") or "gcloud " in step.get("run", ""):
            errors.append(f"runtime order step uses an unexpected client: {step.get('name')}")
    if live.get("env") != {"ACCESS_TOKEN": "${{ steps.auth.outputs.access_token }}"}:
        errors.append("live runtime commits step must use the authenticated access token")
    for required in (*PLAN_LOCATIONS, "nextPageToken", "urllib.request.Request("):
        if required not in live.get("run", ""):
            errors.append(f"live runtime commits step missing: {required}")
    if "locations/-" in live.get("run", ""):
        errors.append("live runtime commits step lists every location at once, which Cloud Run v2 answers only in part")
    if ordering.get("working-directory") != "public" or ordering.get("env") != {"EVENT_NAME": "${{ github.event_name }}"}:
        errors.append("runtime order check must run in the public checkout with the event name")
    if names.index(ORDER) != names.index(APPLY) - 1:
        errors.append("runtime order check must immediately precede apply")
    # The proof step is pinned like the order steps: required strings can be satisfied by a comment
    # or by a script that reads one location, and only the whole body says what runs.
    # The public probe is pinned too. Its relay half must wait for the relay's own identity header:
    # while the relay backend is not live, another service answers at the relay's address. Its
    # first half must wait for each fixed entry point: a listener swap leaves the shared addresses
    # without a listener for minutes after the apply.
    try:
        probe = named(deploy_steps, PROBE)
    except ValueError as error:
        errors.append(str(error))
        return errors
    if probe.get("if") != "steps.apply.outputs.applied == 'true'":
        errors.append("public probe must run after every apply")
    if probe.get("continue-on-error", "false") not in (None, "false"):
        errors.append("public probe tolerates failure")
    if names.index(PROBE) < names.index(READBACK):
        errors.append("public probe must follow the runtime readback")
    try:
        record = named(deploy_steps, RECORD)
        kept = named(deploy_steps, KEPT)
        if names.index(RECORD) >= names.index(PUBLIC_BUILD):
            errors.append("runtime image record must be read before the public build")
        setup = [index for index, step in enumerate(deploy_steps)
                 if step.get("uses", "").startswith("opentofu/setup-opentofu@")]
        if (len(setup) != 1 or not names.index("Authenticate Docker to Artifact Registry") < setup[0] < names.index(RECORD)
                or "if" in deploy_steps[setup[0]] or record.get("if") is not None
                or record.get("working-directory") is not None):
            errors.append("runtime record must follow Docker authentication and OpenTofu setup unconditionally")
        if names.index(KEPT) <= names.index(PROBE):
            errors.append("runtime revision check must follow the public probe")
        if kept.get("if") != "steps.apply.outputs.applied == 'true'" or kept.get("working-directory") != "public/infra":
            errors.append("runtime revision check must run after apply in public/infra")
        image_call = 'python3 tools/runtime-rollout.py image "$image" --outputs "$RUNNER_TEMP/runtime-outputs.json" --at "$DEPLOY_SHA" --registry "$registry"'
        keep_lines = ('local kept\n'
                      f'  kept="$({image_call})"\n'
                      "  if [ -n \"$kept\" ]; then printf '%s' \"$kept\"; return; fi")
        if (public.count("runtime-rollout.py image") != 1 or public.count(image_call) != 1
                or public.index(image_call) > public.index("docker build") or keep_lines not in public):
            errors.append("public build must keep the recorded image before docker build")
        if "runtime-rollout.py image" in private:
            errors.append("private images may not use the public keep decision")
        # The new relay process takes the serving record at its first connection, which the probe
        # gives it; the replaced one exits when it sees that. So the check that it is gone comes
        # after the probe, and it is the last step: nothing after it can turn a deploy that left
        # two relay processes alive into a green run. It reads the state file the revision check
        # writes just before it.
        drained = named(deploy_steps, DRAINED)
        if deploy_steps[-1] is not drained:
            errors.append("replaced relay check must be the last deploy step")
        if names.index(KEPT) != len(deploy_steps) - 2:
            errors.append("revision check must come immediately before the replaced relay check, which reads the state file it writes")
        if (drained.get("if") != "steps.apply.outputs.applied == 'true'" or drained.get("working-directory") != "public"
                or drained.get("continue-on-error", "false") not in (None, "false")
                or drained.get("env") != {"ACCESS_TOKEN": "${{ steps.auth.outputs.access_token }}"}):
            errors.append("replaced relay check must run after every apply in the public checkout, with the deployer's token, and fail the deploy")
        # The command stops by itself after 17 minutes. This is the stop for a read that never ends.
        if drained.get("timeout-minutes") != "20":
            errors.append("replaced relay check must keep its 20 minute limit")
    except ValueError as error:
        errors.append(str(error))
        return errors
    for step in (canonical, live, ordering, named(deploy_steps, READBACK), probe, record, kept, drained, public_step, apply):
        text = step.get("run", "")
        if hashlib.sha256(text.encode()).hexdigest() != RUN_PINS[step["name"]]:
            errors.append(f"runtime step script changed: {step['name']}")
    readback_text = named(deploy_steps, READBACK).get("run", "")
    def managed_ids(text):
        sets = re.findall(r'required = (\{[^\n]+\})', text)
        prefixes = set(re.findall(r'\.startswith\("([^"]+)"\)', text))
        if len(sets) != 1 or len(prefixes) != 1:
            return None
        try:
            return ast.literal_eval(sets[0]), prefixes.pop()
        except (ValueError, SyntaxError):
            return None
    if managed_ids(ordering.get("run", "")) is None or managed_ids(ordering.get("run", "")) != managed_ids(readback_text):
        errors.append("runtime order and readback managed service identities differ")
    if "tofu apply" not in apply.get("run", "") or "tfplan" not in apply.get("run", ""):
        errors.append("runtime apply does not consume the saved plan")
    if apply.get("if") != "env.DEPLOY_OPERATION == 'apply'":
        errors.append("runtime apply condition drifted")
    # Every step after the apply runs on `steps.apply.outputs.applied`. The step's id and the line
    # that writes that output are what make those steps run at all, so the id is held here and the
    # script is pinned with the others.
    if apply.get("id") != "apply":
        errors.append("runtime apply step must keep the id that the steps after it read")
    readback = named(deploy_steps, READBACK).get("run", "")
    for required in (
        'labels.get("hop-source-sha") != hop_sha',
        'labels.get("hop-private-source-sha") != private_sha',
        'required = {"hop-example", "hop-accountd", "hop-console"}',
        "urllib.request.Request(",
        *PLAN_LOCATIONS,
        "if not isinstance(unreachable, list) or unreachable:",
        "nextPageToken",
    ):
        if readback.count(required) != 1:
            errors.append(f"runtime provenance readback missing exact check: {required}")
    if "locations/-" in readback:
        errors.append("runtime provenance readback lists every location at once, which Cloud Run v2 answers only in part")
    # billing-publish.yml starts the offline price id publish when the pin moves on main. This step
    # waits, for up to ten minutes, for the version that names this deploy's pin, so a publish that
    # is still running does not leave the plan reading the previous pin's version. The script is
    # pinned: the wait cannot be cut, the compare cannot be dropped and the payload cannot be
    # printed. The fields are held: it compares against this deploy's pin, it always runs, and it
    # keeps the id the plan inputs read.
    try:
        price_step = named(deploy_steps, PRICE)
    except ValueError as error:
        errors.append(str(error))
        return errors
    price = price_step.get("run", "")
    if "gcloud secrets versions list hop-billing-price-ids" not in price or "curl " in price:
        errors.append("runtime billing price version lookup bypasses the non-executable gcloud path")
    if hashlib.sha256(price.encode()).hexdigest() != RUN_PINS[PRICE]:
        errors.append(f"runtime step script changed: {PRICE}")
    if (set(price_step) != {"id", "name", "env", "run"} or price_step.get("id") != "price_version"
            or price_step.get("env") != {"PRIVATE_SOURCE_SHA": "${{ steps.pin.outputs.commit }}"}):
        errors.append("runtime billing price version step must always run, keep its id, and compare against this deploy's pin")
    workflow_text = path.read_text(encoding="utf-8")
    if "HOP_SYNC_TOKEN" in workflow_text:
        errors.append("runtime workflow retains the broad organization PAT")
    if "secretmanager.googleapis.com" in workflow_text:
        errors.append("runtime workflow downloads Secret Manager JSON through an executable fetch surface")
    if "curl " in readback or "gcloud run services list" in readback:
        errors.append("runtime live readback does not use the all-region structured API path")
    if "self-hosted" in workflow_text:
        errors.append("public runtime workflow may not use a self-hosted runner")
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
    print("runtime deploy authority guard passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
