#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$ROOT" <<'PY'
import importlib.util
import json
import pathlib
import re
import shutil
import subprocess
import sys
import os
import tempfile
import yaml

root = pathlib.Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("guard", root / "tools/runtime-deploy-guard.py")
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)
source = (root / ".github/workflows/runtime-deploy.yml").read_text()
passed = 0


def expect(label, old=None, new=None, first=False, last=False):
    global passed
    with tempfile.TemporaryDirectory() as directory:
        repo = pathlib.Path(directory)
        target = repo / ".github/workflows/runtime-deploy.yml"
        target.parent.mkdir(parents=True)
        text = source
        if old is not None:
            count = text.count(old)
            if count < 1 or (not first and not last and count != 1):
                raise AssertionError(f"{label}: bad mutation target count {count}")
            if last:
                before, separator, after = text.rpartition(old)
                text = before + new + after if separator else text
            else:
                text = text.replace(old, new, 1)
        target.write_text(text)
        errors = guard.check(repo)
        if old is None:
            if errors:
                raise AssertionError(f"clean workflow failed: {errors}")
        elif not errors:
            raise AssertionError(f"guard accepted hostile mutation: {label}")
        passed += 1
        print(f"ok   [{label}]")


expect("clean runtime workflow")
expect("record read is pinned", 'tofu -chdir="$RUNNER_TEMP/runtime-record" output -json > "$RUNNER_TEMP/runtime-outputs.json"', 'true')
expect("revision check is pinned", 'tofu show -json > "$RUNNER_TEMP/runtime-state.json"', 'true')
# The last step: the relay that was replaced has stopped. Each of these would let a deploy that left
# two relay processes alive end green.
drained_call = 'python3 tools/runtime-rollout.py drained --state "$RUNNER_TEMP/runtime-state.json" --project "$PROJECT_ID"'
drained_head = ("      - name: Check that replaced relay revisions have stopped\n"
                "        if: steps.apply.outputs.applied == 'true'\n"
                "        working-directory: public\n")
drained_limit = "        timeout-minutes: 20\n"
drained_step = (drained_head + drained_limit
                + "        env:\n"
                "          ACCESS_TOKEN: ${{ steps.auth.outputs.access_token }}\n"
                "        run: |\n"
                "          set -euo pipefail\n"
                f"          {drained_call}\n")
expect("replaced relay check required", drained_step, "")
expect("replaced relay check is pinned: no time to wait", drained_call, drained_call + " --within 1")
expect("replaced relay check is pinned: no connection kept", drained_call, drained_call + " --keep 0")
expect("replaced relay check is pinned: another api", drained_call, drained_call + " --api http://127.0.0.1:1")
expect("replaced relay check cannot be a comment", drained_call, "true # " + drained_call)
expect("replaced relay check cannot tolerate failure by shell", drained_call, drained_call + " || true")
expect("replaced relay check cannot tolerate failure by setting", drained_head, drained_head + "        continue-on-error: true\n")
expect("replaced relay check runs after every apply", drained_head, drained_head.replace("        if: steps.apply.outputs.applied == 'true'\n", ""))
expect("replaced relay check cannot be switched off", drained_head, drained_head.replace("applied == 'true'", "applied == 'true' && false"))
expect("replaced relay check uses the deployer's token", "          ACCESS_TOKEN: ${{ steps.auth.outputs.access_token }}\n        run: |\n          set -euo pipefail\n          " + drained_call,
       "          ACCESS_TOKEN: ''\n        run: |\n          set -euo pipefail\n          " + drained_call)
expect("replaced relay check must be the last step", drained_step, drained_step + "      - name: Report\n        run: echo done\n")
expect("replaced relay check keeps its time limit", drained_head + drained_limit, drained_head)
expect("replaced relay check's time limit cannot be cut", drained_head + drained_limit, drained_head + "        timeout-minutes: 1\n")
expect("nothing runs between the revision check and the replaced relay check", drained_head,
       "      - name: Rewrite the state\n        run: echo '{\"values\":{\"root_module\":{}}}' > \"$RUNNER_TEMP/runtime-state.json\"\n" + drained_head)
# A pinned script is only as good as the shell that reads it. `true {0}` succeeds without reading
# a line, and the script, the condition and every other checked field stay as they were.
no_shell = "        shell: 'true {0}'\n"
expect("replaced relay check cannot run in another shell", drained_head, drained_head + no_shell)
expect("revision check cannot run in another shell", "      - name: Check that unchanged services kept their revision\n",
       "      - name: Check that unchanged services kept their revision\n" + no_shell)
expect("an unpinned deploy step cannot run in another shell", "      - name: Report plan-only result\n", "      - name: Report plan-only result\n" + no_shell)
expect("deploy job cannot set a default shell", "    environment: component-sync\n",
       "    environment: component-sync\n    defaults:\n      run:\n        shell: 'true {0}'\n")
expect("workflow cannot set a default shell", "jobs:\n  validate:", "defaults:\n  run:\n    shell: 'true {0}'\njobs:\n  validate:")
# Every step after the apply runs on the output the apply step writes under its id.
apply_head = "      - id: apply\n        name: Apply the saved runtime plan\n"
expect("apply step keeps its id", apply_head, apply_head.replace("id: apply", "id: applied"))
expect("apply step writes the output the later steps read", '          echo "applied=true" >> "$GITHUB_OUTPUT"\n', "")
expect("apply output cannot be renamed", 'echo "applied=true" >> "$GITHUB_OUTPUT"', 'echo "apply=true" >> "$GITHUB_OUTPUT"')
expect("apply output cannot be written as false", 'echo "applied=true" >> "$GITHUB_OUTPUT"', 'echo "applied=false" >> "$GITHUB_OUTPUT"')
# Three ways to skip the apply, and every step after it, with a run that still ends green.
expect("apply step cannot set its own operation", apply_head, apply_head + "        env:\n          DEPLOY_OPERATION: plan\n")
expect("deploy operation cannot be fixed to plan", "DEPLOY_OPERATION: ${{ github.event_name == 'workflow_run' && 'apply' || inputs.operation }}", "DEPLOY_OPERATION: plan")
expect("deploy job condition cannot gain a term", "github.event.workflow_run.head_repository.full_name == 'hopmesh/hop') ||",
       "github.event.workflow_run.head_repository.full_name == 'hopmesh/hop' && false) ||")
kept_step_head = "      - name: Check that unchanged services kept their revision\n"
if source.count(kept_step_head) != 1 or not source.endswith(drained_step):
    raise AssertionError("the replaced relay check is not the text this test expects at the end of the workflow")
moved = source.replace(drained_step, "").replace(kept_step_head, drained_step + "\n" + kept_step_head)
expect("replaced relay check cannot move before the revision check", source, moved)
expect("public keep decision required", 'python3 tools/runtime-rollout.py image "$image" --outputs "$RUNNER_TEMP/runtime-outputs.json" --at "$DEPLOY_SHA" --registry "$registry"', 'printf ""')
expect("public image build must be unconditional", "name: Build and push public relay and example images first", "name: Build and push public relay and example images first\n        if: false")
expect("OpenTofu setup must be unconditional", 'uses: opentofu/setup-opentofu@a1320f892987e89d278cc92dc5adc984fb93aca4 # v2.0.2', 'if: false\n        uses: opentofu/setup-opentofu@a1320f892987e89d278cc92dc5adc984fb93aca4 # v2.0.2', last=True)
keep_block = ('            local kept\n'
              '            kept="$(python3 tools/runtime-rollout.py image "$image" --outputs "$RUNNER_TEMP/runtime-outputs.json" --at "$DEPLOY_SHA" --registry "$registry")"\n'
              "            if [ -n \"$kept\" ]; then printf '%s' \"$kept\"; return; fi\n")
expect("dead branch around keep is rejected", keep_block, "            if false; then\n" + keep_block + "            fi\n")
expect("public keep result required", "if [ -n \"$kept\" ]; then printf '%s' \"$kept\"; return; fi", "true")
expect("image record must be unconditional", "name: Read the last applied images", "name: Read the last applied images\n        if: false")
expect("private keep decision forbidden", 'local tagged="${registry}/${image}:${DEPLOY_SHA}"', 'local tagged="${registry}/${image}:${DEPLOY_SHA}"\n            python3 tools/runtime-rollout.py image', last=True)
expect("private build failure line must reach stderr", 'echo "::error::private commercial image build failed for ${image}; detailed output withheld" >&2', 'echo "::error::private commercial image build failed for ${image}; detailed output withheld"')
expect("private push failure line must reach stderr", 'echo "::error::private commercial image push failed for ${image}; detailed output withheld" >&2', 'echo "::error::private commercial image push failed for ${image}; detailed output withheld"')
expect("public image step failure line must reach stderr", 'docker build --no-cache --pull -f "$dockerfile" -t "$tagged" . >&2', 'docker build --no-cache --pull -f "$dockerfile" -t "$tagged" . >&2 || { echo "::error::public image build failed"; exit 1; }')
expect("workflow run must filter main", "    branches: [main]\n  workflow_dispatch:", "  workflow_dispatch:")
expect("workflow level concurrency rejected", "jobs:\n  validate:", "concurrency:\n  group: hop-runtime-deploy\n  cancel-in-progress: false\njobs:\n  validate:")
expect("wrong upstream repository rejected", "head_repository.full_name == 'hopmesh/hop'", "head_repository.full_name == 'hopmesh/legacy'")
expect("canonical CI workflow path required", "github.event.workflow_run.path == '.github/workflows/ci.yml'", "github.event.workflow_run.path == '.github/workflows/fake-ci.yml'")
expect("configuration cannot skip deploy job", "github.repository == 'hopmesh/hop'", "github.repository == 'hopmesh/hop' && vars.GCP_PROJECT_ID != ''")
expect("guard cannot be no-op comment", "run: python3 tools/runtime-deploy-guard.py", "run: true # python3 tools/runtime-deploy-guard.py")
expect("guard cannot tolerate failure", "run: python3 tools/runtime-deploy-guard.py", "run: python3 tools/runtime-deploy-guard.py || true")
expect("validation cannot access private token", "name: Validate OpenTofu roots without cloud credentials", "name: Validate OpenTofu roots without cloud credentials\n        env:\n          PRIVATE_SOURCE_KEY: ${{ secrets.HOP_SYNC_APP_PRIVATE_KEY }}")
expect("private credential cannot be job scoped", "RUNTIME_WIF_PROVIDER: ${{ vars.GCP_RUNTIME_WIF_PROVIDER }}", "PRIVATE_SOURCE_KEY: ${{ secrets.HOP_SYNC_APP_PRIVATE_KEY }}\n      RUNTIME_WIF_PROVIDER: ${{ vars.GCP_RUNTIME_WIF_PROVIDER }}")
expect("private checkout cannot use main", "ref: ${{ steps.pin.outputs.commit }}", "ref: main")
expect("private checkout cannot tolerate failure", "name: Check out pinned private source after public builds", "name: Check out pinned private source after public builds\n        continue-on-error: true")
expect("public images built before commercial names", "build_push hop-relayd services/hop-relayd/Dockerfile", "build_push hop-accountd services/hop-accountd/Dockerfile")
expect("public build requires no-cache", "docker build --no-cache --pull", "docker build --pull", first=True)
expect("private build requires accountd", 'accountd="$(build_push hop-accountd services/hop-accountd/Dockerfile /tmp/accountd-push.log)"', 'accountd="$(build_push missing services/missing/Dockerfile /tmp/accountd-push.log)"')
expect("plan policy rejects delete", 'allowed = {(), ("no-op",), ("read",), ("create",), ("update",)}', 'allowed = {(), ("no-op",), ("read",), ("create",), ("update",), ("delete",)}')
expect("apply consumes saved plan", "tofu apply -input=false -auto-approve -no-color tfplan", "tofu apply -input=false -auto-approve -no-color")
expect("readback requires private source label", 'labels.get("hop-private-source-sha")', 'labels.get("other-label")', last=True)
expect("public workflow rejects self-hosted", "runs-on: ubuntu-latest", "runs-on: [self-hosted, macOS]", first=True)
expect("pull request target prohibited", "pull_request:", "pull_request_target:")

expect("runtime deploy requires component-sync environment", "environment: component-sync", "environment: release")
expect("private source token remains read-only", "permission-contents: read", "permission-contents: write")
expect("private checkout uses minted App token", "token: ${{ steps.private-source-token.outputs.token }}", "token: ${{ github.token }}")
expect("private build output remains withheld", 'docker push "$tagged" >"$log" 2>&1', 'docker push "$tagged" | tee "$log"')
expect("price version lookup uses gcloud", "gcloud secrets versions list hop-billing-price-ids", "curl https://secretmanager.googleapis.com")
# The price step waits for the version that names this deploy's pin, which billing-publish.yml
# starts publishing when the pin moves. Each of these would let a deploy plan against the previous
# pin's version while that publish is still running, or would print the payload.
price_head = "      - id: price_version\n        name: Resolve the highest enabled billing price id version\n"
price_env = "        env:\n          PRIVATE_SOURCE_SHA: ${{ steps.pin.outputs.commit }}\n        run: |\n          set -euo pipefail\n          highest() {\n"
expect("price version wait is pinned: the rounds cannot be cut", "for attempt in $(seq 1 40); do", "for attempt in $(seq 1 1); do")
expect("price version wait is pinned: the pause cannot be cut", '            sleep 15\n            version="$(highest)"\n', '            sleep 0\n            version="$(highest)"\n')
expect("price version wait is pinned: the compare cannot be dropped", 'data.get("private_source_sha") == sys.argv[1]', "True")
expect("price version wait is pinned: the payload cannot be printed", '          version="$(highest)"\n          for attempt',
       '          gcloud secrets versions access latest --secret hop-billing-price-ids --project "$PROJECT_ID"\n          version="$(highest)"\n          for attempt')
expect("price version step compares against this deploy's pin", price_head + price_env,
       price_head + price_env.replace("${{ steps.pin.outputs.commit }}", "${{ github.sha }}"))
expect("price version step cannot lose its pin", price_head + price_env, price_head + price_env.replace("        env:\n          PRIVATE_SOURCE_SHA: ${{ steps.pin.outputs.commit }}\n", ""))
expect("price version step keeps its id", price_head, price_head.replace("id: price_version", "id: price"))
expect("price version step cannot be skipped", price_head, price_head + "        if: false\n")
expect("price version step cannot be cut short", price_head, price_head + "        timeout-minutes: 1\n")

expect("canonical ancestry required", 'git merge-base --is-ancestor "$DEPLOY_SHA" "$tip"', 'true', first=True)
expect("canonical ancestry cannot ignore failure", 'not on canonical main"; exit 1; }', 'not on canonical main"; exit 1; } || true')
expect("canonical step cannot skip", "      - name: Verify exact canonical source\n", "      - name: Verify exact canonical source\n        if: false\n")
expect("runtime configuration preflight cannot skip", "      - name: Prove trusted event and required configuration\n", "      - name: Prove trusted event and required configuration\n        if: false\n")
expect("runtime configuration preflight cannot tolerate failure", "      - name: Prove trusted event and required configuration\n", "      - name: Prove trusted event and required configuration\n        continue-on-error: false\n")
expect("canonical manual tip required", 'test "$tip" = "$DEPLOY_SHA" || { echo "::error::manual deploy superseded by $tip"; exit 1; }', 'true', first=True)
expect("order manual tip required", 'test "$tip" = "$DEPLOY_SHA" || { echo "::error::manual deploy superseded by $tip"; exit 1; }', 'true', last=True)
expect("order tip argument required", 'python3 - "$DEPLOY_SHA" "$tip" "$RUNNER_TEMP/live-runtime-commits.json"', 'python3 - "$DEPLOY_SHA" "$RUNNER_TEMP/live-runtime-commits.json"')
expect("unreachable regions refused", 'if not isinstance(unreachable, list) or unreachable:', 'if False:', first=True)
expect("managed service identities agree", 'required = {"hop-example", "hop-accountd", "hop-console"}', 'required = {"hop-example", "hop-accountd", "different"}', last=True)
expect("canonical fetch required", 'git fetch --no-tags --quiet origin refs/heads/main', 'true', first=True)
expect("live reader must occur once", "      - name: Read live runtime commits\n", "      - name: Read live runtime commits\n        run: true\n      - name: Read live runtime commits\n")
expect("order check must occur once", "      - name: Refuse an out-of-order apply\n", "      - name: Refuse an out-of-order apply\n        run: true\n      - name: Refuse an out-of-order apply\n")
expect("live reader requires apply condition", "      - name: Read live runtime commits\n        if: env.DEPLOY_OPERATION == 'apply'\n", "      - name: Read live runtime commits\n")
expect("live reader cannot tolerate failure", "      - name: Read live runtime commits\n", "      - name: Read live runtime commits\n        continue-on-error: true\n")
expect("order check cannot tolerate failure", "      - name: Refuse an out-of-order apply\n", "      - name: Refuse an out-of-order apply\n        continue-on-error: true\n")
expect("order check must use public checkout", "      - name: Refuse an out-of-order apply\n        if: env.DEPLOY_OPERATION == 'apply'\n        working-directory: public\n", "      - name: Refuse an out-of-order apply\n        if: env.DEPLOY_OPERATION == 'apply'\n        working-directory: .\n")
expect("order check requires strict shell", "      - name: Refuse an out-of-order apply\n        if: env.DEPLOY_OPERATION == 'apply'\n        working-directory: public\n        env:\n          EVENT_NAME: ${{ github.event_name }}\n        run: |\n          set -euo pipefail", "      - name: Refuse an out-of-order apply\n        if: env.DEPLOY_OPERATION == 'apply'\n        working-directory: public\n        env:\n          EVENT_NAME: ${{ github.event_name }}\n        run: |\n          true")
expect("live reader requires authentication", "      - name: Read live runtime commits\n        if: env.DEPLOY_OPERATION == 'apply'\n        env:\n          ACCESS_TOKEN: ${{ steps.auth.outputs.access_token }}\n", "      - name: Read live runtime commits\n        if: env.DEPLOY_OPERATION == 'apply'\n")
expect("live reader requires urllib request", "urllib.request.Request(", "make_request(", first=True)
expect("live reader reads the planned locations", "/locations/{location}/services", "/locations/us-central1/services", first=True)
expect("live reader cannot list every location at once", "/locations/{location}/services", "/locations/-/services", first=True)
expect("live reader rejects curl", 'import json, os, re, sys, urllib.parse, urllib.request', 'import json, os, re, sys, urllib.parse, urllib.request\n          # curl forbidden', first=True)
expect("order check rejects gcloud", "          import json, re, subprocess, sys\n", "          import json, re, subprocess, sys\n          # gcloud forbidden\n")
expect("runtime order immediately precedes apply", "      - id: apply\n", "      - name: Inserted step\n        run: true\n\n      - id: apply\n")
order_start = source.index("      - name: Refuse an out-of-order apply\n")
apply_start = source.index("      - id: apply\n", order_start)
apply_end = source.index("      - name: Report plan-only result\n", apply_start)
expect("order check cannot run after apply", source[order_start:apply_end],
       source[apply_start:apply_end] + source[order_start:apply_start])
expect("order check requires apply condition", "      - name: Refuse an out-of-order apply\n        if: env.DEPLOY_OPERATION == 'apply'\n", "      - name: Refuse an out-of-order apply\n")
expect("live service pagination required", 'page = data.get("nextPageToken")', 'page = None', first=True)
expect("descendant refusal cannot be warning", '::error::deploy superseded:', '::warning::deploy superseded:')
expect("private staging output remains withheld", 'private-stage.log" 2>&1', 'private-stage.log"')
expect("runtime readback reads the planned locations", "/locations/{location}/services", "/locations/us-central1/services", last=True)
expect("runtime readback cannot list every location at once", "/locations/{location}/services", "/locations/-/services", last=True)
expect("runtime readback reads prior locations", 'collect(((plan.get("prior_state") or {}).get("values") or {}).get("root_module") or {})', 'pass', last=True)
expect("runtime readback reads planned locations", 'collect((plan.get("planned_values") or {}).get("root_module") or {})', 'pass', last=True)
expect("runtime readback refuses a partial list", 'if not isinstance(unreachable, list) or unreachable:', 'if False:', last=True)
expect("live reader ignores data sources", 'if resource.get("mode") == "managed" and resource.get("type")', 'if resource.get("type")', first=True)
expect("runtime readback ignores data sources", 'if resource.get("mode") == "managed" and resource.get("type")', 'if resource.get("type")', last=True)
expect("runtime readback keeps regional identities", 'services[match.group(1)] = item', 'services[match.group(1).rsplit("/", 1)[-1]] = item')
expect("runtime readback requires planned services", 'missing = sorted((required - names) | (planned - services.keys()))', 'missing = sorted(required - names)')
expect("probe waits for the relay identity", 'raise SystemExit(0 if values == ["hop-relayd"] else 1)', 'raise SystemExit(0)')
expect("probe identity wait cannot be skipped", 'if [ "$status" = 200 ] && python3 - "$identity"', 'if true || python3 - "$identity"')
expect("probe cannot tolerate failure", "      - name: Probe public runtime entry points\n", "      - name: Probe public runtime entry points\n        continue-on-error: true\n")
expect("probe waits out a listener swap", '[ "$attempt" -lt 60 ] || { echo "::error::$entry did not answer"; exit 1; }', "break")
expect("runtime readback pagination required", 'page = data.get("nextPageToken")', 'page = None', last=True)
expect("switch exemptions reject replacement", 'actions == ("delete",) and address in deletes', 'address in deletes')
expect("switch must match the plan", 'not (planned is (target == "true") or planned == target)', 'False')
expect("switch reads the planned variable", 'planned = data.get("variables", {}).get("relays_enabled", {}).get("value")', 'planned = target')
expect("alert address is forwarded", '"alert_email": "ALERT_EMAIL"', '"alert_email": ""')
expect("alert address stays a secret", "ALERT_EMAIL: ${{ secrets.ALERT_EMAIL }}", "ALERT_EMAIL: ${{ vars.ALERT_EMAIL }}")

# Execute the actual shell steps against a clone and a bare local origin.
workflow = guard.load(root / ".github/workflows/runtime-deploy.yml")
deploy_steps = guard.steps(workflow["jobs"]["deploy"])
canonical_run = guard.named(deploy_steps, "Verify exact canonical source")["run"]
order_run = guard.named(deploy_steps, "Refuse an out-of-order apply")["run"]
with tempfile.TemporaryDirectory(prefix="runtime-order-") as directory:
    directory = pathlib.Path(directory)
    bare, author, repo = (directory / name for name in ("origin.git", "author", "clone"))
    def command(*args, cwd=directory):
        return subprocess.run(args, cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()
    command("git", "init", "--bare", "-q", str(bare))
    command("git", "init", "-q", "-b", "main", str(author))
    def git(*args):
        return command("git", *args, cwd=author)
    git("config", "user.name", "Runtime Test")
    git("config", "user.email", "runtime@example.test")
    git("config", "commit.gpgsign", "false")
    (author / "tools").mkdir()
    (author / "infra").mkdir()
    (author / "tools/private-source-pin.py").write_text("pass\n")
    (author / "infra/private-source.lock").write_text("fixture\n")
    git("add", "tools", "infra")
    git("commit", "-q", "-m", "A")
    a = git("rev-parse", "HEAD")
    git("checkout", "-q", "-b", "side")
    git("commit", "-q", "--allow-empty", "-m", "S")
    side = git("rev-parse", "HEAD")
    git("checkout", "-q", "-b", "unmerged", a)
    git("commit", "-q", "--allow-empty", "-m", "U")
    unmerged = git("rev-parse", "HEAD")
    git("checkout", "-q", "main")
    git("commit", "-q", "--allow-empty", "-m", "B")
    b = git("rev-parse", "HEAD")
    git("commit", "-q", "--allow-empty", "-m", "C")
    c = git("rev-parse", "HEAD")
    git("merge", "-q", "--no-ff", "side", "-m", "M")
    merge = git("rev-parse", "HEAD")
    git("remote", "add", "origin", str(bare))
    git("push", "-q", "origin", "main", "unmerged")
    command("git", "clone", "-q", "-b", "main", str(bare), str(repo))
    command("git", "fetch", "-q", "origin", "unmerged", cwd=repo)
    env = dict(os.environ, RUNNER_TEMP=str(directory), EVENT_NAME="workflow_run")
    def shell_case(label, script, deploy, accepted, contains=(), excludes=(), event="workflow_run", extra=None):
        global passed
        values = dict(env, DEPLOY_SHA=deploy, EVENT_NAME=event, **(extra or {}))
        result = subprocess.run(["bash", "-c", script], cwd=repo, env=values, capture_output=True, text=True)
        output = result.stdout + result.stderr
        if (result.returncode == 0) != accepted or any(x not in output for x in contains) or any(x in output for x in excludes):
            raise AssertionError(f"{label}: exit {result.returncode}: {output}")
        passed += 1
        print(f"ok   [{label}]")
    def checkout(sha):
        command("git", "checkout", "-q", "--detach", sha, cwd=repo)
    def entries(**values):
        return {f"locations/r/services/{name}": {"source": source, "private": None}
                for name, source in values.items()}
    def order_case(label, deploy, data, accepted, contains=(), excludes=(), **kwargs):
        (directory / "live-runtime-commits.json").write_text(json.dumps(data))
        shell_case(label, order_run, deploy, accepted, contains, excludes, **kwargs)

    checkout(b)
    shell_case("canonical ancestor accepted", canonical_run, b, True)
    shell_case("canonical manual behind refused", canonical_run, b, False, ("manual deploy superseded",), event="workflow_dispatch")
    checkout(merge)
    shell_case("canonical manual tip accepted", canonical_run, merge, True, event="workflow_dispatch")
    checkout(unmerged)
    shell_case("canonical off main refused", canonical_run, unmerged, False, ("not on canonical main",))
    checkout(b)
    order_case("ancestor accepted", b, entries(old=a), True, ("1 services at or behind",))
    order_case("equal accepted", b, entries(same=b), True, ("1 services at or behind",))
    order_case("descendant refused", b, entries(new=c), False, ("deploy superseded: locations/r/services/new",))
    order_case("only descendant named", b, entries(old=a, new=c), False,
               ("deploy superseded: locations/r/services/new",), ("locations/r/services/old",))
    order_case("two descendants refused", b, entries(new=c, newer=merge), False,
               ("deploy superseded: locations/r/services/new ", "deploy superseded: locations/r/services/newer "))
    order_case("merge accepts ancestor", merge, entries(old=b), True)
    order_case("merge descendant refused", b, entries(new=merge), False, ("deploy superseded:",))
    order_case("second parent accepted", merge, entries(old=side), True)
    order_case("second parent descendant refused", side, entries(new=merge), False, ("deploy superseded:",))
    order_case("empty services accepted", b, {}, True, ("0 services at or behind",))
    order_case("list rejected", b, [], False, ("invalid live runtime commits",))
    order_case("non-string label rejected", b, {"x": {"source": 1, "private": None}}, False, ("invalid live runtime commits",))
    order_case("unmanaged unlabeled ignored", b, entries(unmanaged=None), True, ("1 not managed by this workflow",))
    order_case("private label marks managed", b, {"locations/r/services/custom": {"source": None, "private": "private"}},
               False, ("only a deploy of the tip",))
    order_case("relay name marks managed", b, entries(**{"hop-relay-r": None}),
               False, ("only a deploy of the tip",))
    for label, value in (("missing", None), ("malformed", "bad"), ("unknown", "0" * 40), ("unrelated", unmerged)):
        managed = entries(**{"hop-example": value})
        order_case(f"{label} behind refused", b, managed, False, ("only a deploy of the tip",))
        order_case(f"{label} at tip allowed", merge, managed, True, ("replaced because this deploy is the tip",))
    order_case("manual order tip accepted", merge, {}, True, event="workflow_dispatch")
    order_case("manual order behind refused", b, {}, False, ("manual deploy superseded",), event="workflow_dispatch")
    order_case("off main refused at order", unmerged, {}, False, ("no longer on canonical main",))
    checkout(b)
    shell_case("canonical before rewrite accepted", canonical_run, b, True)
    command("git", "--git-dir", str(bare), "update-ref", "refs/heads/main", a)
    order_case("rewrite before apply refused", b, {}, False, ("no longer on canonical main",))
    command("git", "--git-dir", str(bare), "update-ref", "refs/heads/main", merge)
    bin_dir = directory / "bin"
    bin_dir.mkdir()
    real_git = shutil.which("git")
    shim = bin_dir / "git"
    shim.write_text(f'#!/bin/sh\nif [ "$1" = merge-base ] && [ "$3" = "$FAIL_LABEL" ]; then exit 2; fi\nexec "{real_git}" "$@"\n')
    shim.chmod(0o755)
    order_case("hard comparison error refused", b, entries(old=a), False, ("could not compare runtime commits",),
               extra={"PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}", "FAIL_LABEL": a})
    command("git", "remote", "remove", "origin", cwd=repo)
    shell_case("canonical fetch failure refused", canonical_run, b, False)
    order_case("order fetch failure refused", b, {}, False)

# Run the two steps that read live Cloud Run services as whole shells, against a saved plan fixture
# and a urlopen replaced through sitecustomize. The fake answers one location at a time, the way
# Cloud Run v2 does, and records every URL so a case can prove which locations were read.
def service_plan(prior, planned, nested=()):
    def resources(services):
        return [{"mode": "managed", "type": "google_cloud_run_v2_service", "name": f"s{index}",
                 "values": {"location": location, "name": name}}
                for index, (location, name) in enumerate(services)]
    return {
        "prior_state": {"values": {"root_module": {"resources": resources(prior) + [
            # A location on another resource type is not a Cloud Run location to read.
            {"mode": "managed", "type": "google_compute_region_network_endpoint_group", "name": "relay",
             "values": {"location": "europe-west1"}},
            # A data source of the same type reads a service this root does not manage, and a
            # deferred one has no location yet. Neither is a location to read or a reason to stop.
            {"mode": "data", "type": "google_cloud_run_v2_service", "name": "elsewhere",
             "values": {"location": "us-west1", "name": "hop-console"}},
            {"mode": "data", "type": "google_cloud_run_v2_service", "name": "deferred", "values": {}},
        ]}}},
        "planned_values": {"root_module": {"resources": resources(planned),
                                           "child_modules": [{"resources": resources(nested)}]}},
    }

FIXED = [("us-central1", "hop-example"), ("us-central1", "hop-accountd"), ("us-central1", "hop-console")]
one_location = service_plan(FIXED, FIXED)
two_locations = service_plan(FIXED, FIXED, nested=[("us-east1", "hop-relay-us-east1")])
PLAN_PATH = "/tmp/runtime-plan.json"
live_run = guard.named(deploy_steps, "Read live runtime commits")["run"]
assert live_run.count(PLAN_PATH) == 1, "live reader must name the saved plan once"
sitecustomize = '''
import io, json, os, urllib.error, urllib.request
class Response:
    def __init__(self, value): self.value = json.dumps(value)
    def __enter__(self): return io.BytesIO(self.value.encode())
    def __exit__(self, *args): pass
def fake(request):
    mode = os.environ["TEST_MODE"]
    url = request.full_url
    with open(os.environ["CALLS_LOG"], "a", encoding="utf-8") as log:
        log.write(url + "\\n")
    location = url.split("/locations/", 1)[1].split("/", 1)[0]
    if mode == "error":
        raise urllib.error.HTTPError(url, 500, "failed", {}, io.BytesIO(b"secret-response-body"))
    if mode == "malformed": return Response({"services": {}})
    one = {"name": "projects/p/locations/us-central1/services/one",
           "labels": {"hop-source-sha": "a" * 40, "hop-private-source-sha": "b" * 40}}
    two = {"name": "projects/p/locations/us-central1/services/two"}
    if location == "us-central1":
        if "pageToken=next" in url: return Response({"services": [one if mode == "duplicate" else two]})
        return Response({"services": [one], "nextPageToken": "next"})
    if location == "us-east1":
        if mode == "unreachable": return Response({"unreachable": ["projects/p/locations/us-east1"]})
        if mode == "unreachable is not a list": return Response({"services": [], "unreachable": False})
        if mode == "foreign": return Response({"services": [{"name": "projects/p/locations/us-west1/services/one"}]})
        # The same service id in a second location is a different service.
        return Response({"services": [{"name": "projects/p/locations/us-east1/services/one"}]})
    raise RuntimeError("a location outside the saved plan was read")
urllib.request.urlopen = fake
'''
with tempfile.TemporaryDirectory(prefix="runtime-live-") as directory:
    directory = pathlib.Path(directory)
    path = directory / "live-runtime-commits.json"
    plan_path = directory / "runtime-plan.json"
    calls_log = directory / "calls.log"
    (directory / "sitecustomize.py").write_text(sitecustomize)
    script = live_run.replace(PLAN_PATH, str(plan_path))
    for mode, token, plan, accepted in (
        ("pages", "fake-bearer-secret", two_locations, True),
        ("error", "fake-bearer-secret", two_locations, False),
        ("malformed", "fake-bearer-secret", two_locations, False),
        ("unreachable", "fake-bearer-secret", two_locations, False),
        ("unreachable is not a list", "fake-bearer-secret", two_locations, False),
        ("duplicate", "fake-bearer-secret", two_locations, False),
        ("foreign", "fake-bearer-secret", two_locations, False),
        ("empty", "", two_locations, False),
        ("no plan", "fake-bearer-secret", None, False),
        ("no locations", "fake-bearer-secret", service_plan([], []), False),
        ("wildcard location", "fake-bearer-secret", service_plan([("-", "hop-console")], FIXED), False),
        ("path in location", "fake-bearer-secret", service_plan([], [("us-central1/../x", "hop-console")]), False),
    ):
        for leftover in (path, plan_path, calls_log):
            leftover.unlink(missing_ok=True)
        if plan is not None:
            plan_path.write_text(json.dumps(plan))
        calls_log.write_text("")
        env = dict(os.environ, TEST_MODE=mode, ACCESS_TOKEN=token, PROJECT_ID="test",
                   RUNNER_TEMP=str(directory), PYTHONPATH=str(directory), CALLS_LOG=str(calls_log))
        result = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True)
        output = result.stdout + result.stderr
        calls = calls_log.read_text().split()
        if (result.returncode == 0) != accepted or "secret-response-body" in output or "fake-bearer-secret" in output:
            raise AssertionError(f"live reader {mode}: exit {result.returncode}: {output}")
        if any("/locations/-/" in url or "europe-west1" in url or "us-west1" in url for url in calls):
            raise AssertionError(f"live reader {mode}: read a location the plan does not manage: {calls}")
        if mode == "pages":
            if json.loads(path.read_text()) != {
                "locations/us-central1/services/one": {"source": "a" * 40, "private": "b" * 40},
                "locations/us-central1/services/two": {"source": None, "private": None},
                "locations/us-east1/services/one": {"source": None, "private": None},
            }:
                raise AssertionError("live reader lost pages, locations, or labels")
            base = "https://run.googleapis.com/v2/projects/test/locations/"
            if calls != [base + "us-central1/services", base + "us-central1/services?pageToken=next", base + "us-east1/services"]:
                raise AssertionError(f"live reader made unexpected calls: {calls}")
        if mode == "unreachable" and "live runtime inventory is incomplete: us-east1" not in output:
            raise AssertionError("partial inventory did not fail closed")
        if not accepted and not mode.startswith("unreachable") and "live runtime commits could not be read" not in output:
            raise AssertionError(f"live reader {mode}: missing fixed error")
        if mode in ("no plan", "no locations", "wildcard location", "path in location", "empty") and calls:
            raise AssertionError(f"live reader {mode}: called the API without a valid plan: {calls}")
        if not accepted and path.exists():
            raise AssertionError(f"live reader {mode}: wrote an inventory after refusing")
        passed += 1
        print(f"ok   [live reader {mode}]")

readback_run = guard.named(deploy_steps, guard.READBACK)["run"]
assert readback_run.count(PLAN_PATH) == 1, "readback must name the saved plan once"
readback_fake = '''
import io, json, os, urllib.error, urllib.request
class Response:
    def __init__(self, value): self.value = json.dumps(value)
    def __enter__(self): return io.BytesIO(self.value.encode())
    def __exit__(self, *args): pass
def service(location, name, source="a" * 40, private="b" * 40):
    return {"name": f"projects/p/locations/{location}/services/{name}",
            "labels": {"hop-source-sha": source, "hop-private-source-sha": private}}
def fake(request):
    mode = os.environ["TEST_MODE"]
    url = request.full_url
    with open(os.environ["CALLS_LOG"], "a", encoding="utf-8") as log:
        log.write(url + "\\n")
    location = url.split("/locations/", 1)[1].split("/", 1)[0]
    if mode == "error":
        raise urllib.error.HTTPError(url, 500, "failed", {}, io.BytesIO(b"secret-response-body"))
    if location == "us-central1":
        if "pageToken=next" in url:
            if mode == "missing": return Response({"services": []})
            if mode == "foreign": return Response({"services": [service("us-east1", "hop-console")]})
            stale = "c" * 40 if mode in ("shadowed", "stale console") else "a" * 40
            return Response({"services": [service(location, "hop-console", source=stale)]})
        # An unmanaged neighbour carries no labels and must not fail the proof.
        return Response({"services": [service(location, "hop-example"), service(location, "hop-accountd"),
                                      {"name": "projects/p/locations/us-central1/services/other"}],
                         "nextPageToken": "next"})
    if location == "us-east1":
        if mode == "unreachable": return Response({"unreachable": ["projects/p/locations/us-east1"]})
        if mode == "unreachable is not a list": return Response({"services": [service(location, "hop-relay-us-east1")], "unreachable": False})
        if mode == "planned relay missing": return Response({"services": []})
        if mode == "stale relay": return Response({"services": [service(location, "hop-relay-us-east1", source="c" * 40)]})
        if mode == "stale private": return Response({"services": [service(location, "hop-relay-us-east1", private="c" * 40)]})
        relay = [service(location, "hop-relay-us-east1")]
        # A healthy service with the same id in a later location must not hide the stale one.
        return Response({"services": relay + ([service(location, "hop-console")] if mode == "shadowed" else [])})
    raise RuntimeError("a location outside the saved plan was read")
urllib.request.urlopen = fake
'''
with tempfile.TemporaryDirectory(prefix="runtime-readback-") as directory:
    directory = pathlib.Path(directory)
    plan_path = directory / "runtime-plan.json"
    calls_log = directory / "calls.log"
    (directory / "sitecustomize.py").write_text(readback_fake)
    script = readback_run.replace(PLAN_PATH, str(plan_path))
    unread = "live runtime services could not be read back"
    for mode, relays, plan, accepted, message in (
        ("relays on", "true", two_locations, True, "verified 4 live runtime services at hop=aaaaaaaa private=bbbbbbbb; other services left unchecked: 1"),
        ("relays off", "false", one_location, True, "verified 3 live runtime services at hop=aaaaaaaa private=bbbbbbbb; other services left unchecked: 1"),
        # A service the plan manages is checked whatever it is called.
        ("planned without labels", "false", service_plan(FIXED, FIXED + [("us-central1", "other")]), False,
         "locations/us-central1/services/other carries wrong hop-source-sha"),
        ("missing", "true", two_locations, False, "missing runtime services: ['hop-console', 'locations/us-central1/services/hop-console']"),
        ("planned relay missing", "true", two_locations, False, "missing runtime services: ['locations/us-east1/services/hop-relay-us-east1']"),
        ("no relay", "true", one_location, False, "relay fleet enabled but no regional relay service is live"),
        ("stale console", "false", one_location, False, "locations/us-central1/services/hop-console carries wrong hop-source-sha"),
        ("shadowed", "true", two_locations, False, "locations/us-central1/services/hop-console carries wrong hop-source-sha"),
        ("stale relay", "true", two_locations, False, "locations/us-east1/services/hop-relay-us-east1 carries wrong hop-source-sha"),
        ("stale private", "true", two_locations, False, "locations/us-east1/services/hop-relay-us-east1 carries wrong hop-private-source-sha"),
        ("foreign", "true", two_locations, False, unread),
        ("unreachable", "true", two_locations, False, unread),
        ("unreachable is not a list", "true", two_locations, False, unread),
        ("error", "true", two_locations, False, unread),
        ("no plan", "true", None, False, unread),
        ("wildcard location", "true", service_plan([("-", "hop-console")], FIXED), False, unread),
    ):
        plan_path.unlink(missing_ok=True)
        if plan is not None:
            plan_path.write_text(json.dumps(plan))
        calls_log.write_text("")
        env = dict(os.environ, TEST_MODE=mode, ACCESS_TOKEN="fake-bearer-secret", PROJECT_ID="test",
                   DEPLOY_SHA="a" * 40, PRIVATE_SOURCE_SHA="b" * 40, RELAYS_ENABLED=relays,
                   PYTHONPATH=str(directory), CALLS_LOG=str(calls_log))
        result = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True)
        output = result.stdout + result.stderr
        calls = calls_log.read_text().split()
        if (result.returncode == 0) != accepted or message not in output:
            raise AssertionError(f"readback {mode}: exit {result.returncode}: {output}")
        if "secret-response-body" in output or "fake-bearer-secret" in output:
            raise AssertionError(f"readback {mode}: leaked a secret: {output}")
        if any("/locations/-/" in url or "europe-west1" in url or "us-west1" in url for url in calls):
            raise AssertionError(f"readback {mode}: read a location the plan does not manage: {calls}")
        if mode == "relays on":
            base = "https://run.googleapis.com/v2/projects/test/locations/"
            if calls != [base + "us-central1/services", base + "us-central1/services?pageToken=next", base + "us-east1/services"]:
                raise AssertionError(f"readback made unexpected calls: {calls}")
        if mode in ("no plan", "wildcard location") and calls:
            raise AssertionError(f"readback {mode}: called the API without a valid plan: {calls}")
        passed += 1
        print(f"ok   [readback {mode}]")

# Run the price version step as a whole shell. gcloud answers from a scenario and sleep only
# counts, so a case shows which versions the step read and how many times it waited. The step must
# end on the version that names this deploy's pin when one appears, wait only while a version it
# can read names another commit, and never print a payload.
price_run = guard.named(deploy_steps, guard.PRICE)["run"]
PRICE_LIST = "/tmp/price-versions.json"
assert price_run.count(PRICE_LIST) == 2, "price version step must name its list file twice"
fake_gcloud = '''#!/usr/bin/env python3
import json, os, sys
path = os.environ["PRICE_STATE"]
with open(path, encoding="utf-8") as handle:
    state = json.load(handle)
args = sys.argv[1:]
def answer(key):
    index = state.get(key + "_calls", 0)
    state[key + "_calls"] = index + 1
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(state, handle)
    return state[key][min(index, len(state[key]) - 1)]
if args[:4] == ["secrets", "versions", "list", "hop-billing-price-ids"] and "--filter=state=ENABLED" in args and "--format=json" in args:
    versions = answer("lists")
    if versions is None:
        sys.exit("PERMISSION_DENIED")
    print(json.dumps([{"name": f"projects/p/secrets/hop-billing-price-ids/versions/{value}"} for value in versions]))
elif args[:3] == ["secrets", "versions", "access"] and args[4:6] == ["--secret", "hop-billing-price-ids"]:
    state.setdefault("read", []).append(args[3])
    payload = answer("reads")
    if payload is None:
        sys.exit("PERMISSION_DENIED")
    sys.stdout.write(payload)
else:
    sys.exit(f"a call the price version step does not make: {args}")
'''
PRICE_PIN, PRICE_OTHER = "b" * 40, "c" * 40
def price_payload(sha):
    return json.dumps({"base": "price_payloadA", "reach": "price_payloadB", "observability": "price_payloadC",
                       "private_source_sha": sha})
with tempfile.TemporaryDirectory(prefix="runtime-price-") as directory:
    directory = pathlib.Path(directory)
    bin_dir = directory / "bin"
    bin_dir.mkdir()
    (bin_dir / "gcloud").write_text(fake_gcloud)
    (bin_dir / "gcloud").chmod(0o755)
    state_path, output_path, sleep_log = (directory / name for name in ("state.json", "output", "sleeps"))
    # A function wins over a sleep on PATH and over a shell that has sleep built in.
    script = ('sleep() { printf "%s\\n" "$1" >> "$SLEEP_LOG"; }\n'
              + price_run.replace(PRICE_LIST, str(directory / "price-versions.json")))
    for label, lists, reads, value, read_versions, waits, message in (
        ("names the pin at once", [[2, 3]], [price_payload(PRICE_PIN)], "3", ["3"], 0, ""),
        ("publish adds a version", [[2], [2, 3]], [price_payload(PRICE_OTHER), price_payload(PRICE_PIN)], "3", ["2", "3"], 1,
         "price id version 2 is for another private source commit; waiting for the offline publish (1 of 40)"),
        ("publish adds a version after two rounds", [[2], [2], [2, 3]],
         [price_payload(PRICE_OTHER), price_payload(PRICE_OTHER), price_payload(PRICE_PIN)], "3", ["2", "2", "3"], 2,
         "waiting for the offline publish (2 of 40)"),
        ("no version names the pin", [[2, 3]], [price_payload(PRICE_OTHER)], "3", ["3"] * 40, 39,
         "::warning::no enabled price id version names the pinned private source commit after ten minutes; the plan decides"),
        ("payload that is not JSON is not the pin", [[2], [2, 3]], ["price_payloadA", price_payload(PRICE_PIN)], "3", ["2", "3"], 1,
         "waiting for the offline publish (1 of 40)"),
        ("payload that is not an object is not the pin", [[2], [2, 3]], [json.dumps([PRICE_PIN, "price_payloadA"]), price_payload(PRICE_PIN)],
         "3", ["2", "3"], 1, "waiting for the offline publish (1 of 40)"),
        ("version cannot be read", [[2, 3]], [None], "3", ["3"], 0,
         "::warning::price id version 3 could not be read; not waiting for the offline publish"),
        ("versions cannot be listed", [None], [price_payload(PRICE_PIN)], None, [], 0,
         "::error::enabled billing price versions could not be listed"),
        ("list fails during the wait", [[2, 3], None], [price_payload(PRICE_OTHER)], None, ["3"], 1,
         "::error::enabled billing price versions could not be listed"),
        ("no enabled version", [[]], [price_payload(PRICE_PIN)], None, [], 0, "hop-billing-price-ids has no enabled numeric version"),
    ):
        state_path.write_text(json.dumps({"lists": lists, "reads": reads}))
        output_path.write_text("")
        sleep_log.write_text("")
        env = dict(os.environ, PATH=f"{bin_dir}{os.pathsep}{os.environ['PATH']}", PROJECT_ID="test",
                   RUNNER_TEMP=str(directory), GITHUB_OUTPUT=str(output_path), PRIVATE_SOURCE_SHA=PRICE_PIN,
                   PRICE_STATE=str(state_path), SLEEP_LOG=str(sleep_log))
        result = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True, timeout=300)
        output = result.stdout + result.stderr
        made = json.loads(state_path.read_text()).get("read", [])
        waited = sleep_log.read_text().split()
        if (result.returncode == 0) != (value is not None) or message not in output:
            raise AssertionError(f"price version {label}: exit {result.returncode}: {output}")
        if output_path.read_text() != (f"value={value}\n" if value is not None else ""):
            raise AssertionError(f"price version {label}: wrote {output_path.read_text()!r}")
        if made != read_versions or waited != ["15"] * waits:
            raise AssertionError(f"price version {label}: read {made}, waited {waited}")
        if "price_payload" in output or any("price_payload" in log.read_text() for log in directory.glob("*.log")):
            raise AssertionError(f"price version {label}: printed a payload: {output}")
        passed += 1
        print(f"ok   [price version {label}]")

# Run the actual saved-plan policy with prior state and a proposed change.
workflow = guard.load(root / ".github/workflows/runtime-deploy.yml")
policy = guard.named(guard.steps(workflow["jobs"]["deploy"]), "Refuse runtime deletion or replacement")["run"]
match = re.search(r"(?ms)<<'PY'\n(.*?)\n\s*PY", policy)
assert match, "runtime plan policy heredoc missing"
on_deletes = [
    "google_compute_url_map.off[0]",
    "google_compute_target_https_proxy.off[0]",
    "google_compute_global_forwarding_rule.off_https[0]",
    "google_compute_global_forwarding_rule.off_https_v6[0]",
]
off_deletes = [
    f"{name}[0]" for name in (
        "google_compute_backend_service.relay", "google_compute_url_map.relay",
        "google_compute_target_https_proxy.relay", "google_compute_global_forwarding_rule.https",
        "google_compute_global_forwarding_rule.https_v6",
        "google_logging_project_sink.relay", "google_logging_project_exclusion.relay_from_default",
        "google_logging_metric.relay_failed", "google_logging_metric.relay_restart",
        "google_monitoring_uptime_check_config.relay", "google_monitoring_alert_policy.relay_outside",
    )
] + [
    f'{name}["us-central1"]' for name in (
        "google_cloud_run_v2_service.relay",
        "google_compute_region_network_endpoint_group.relay",
        "google_compute_backend_service.relay_region",
    )
]
def policy_case(label, before, target, address, actions, accepted):
    global passed
    prior = [{"address": f"google_compute_url_map.{before}[0]"}]
    if before == "relay":
        prior.append({"address": 'google_cloud_run_v2_service.relay["us-central1"]',
                      "type": "google_cloud_run_v2_service", "name": "relay", "index": "us-central1"})
    # The deploy sets the switch through TF_VAR_relays_enabled, which OpenTofu records as text.
    plan = {"prior_state": {"values": {"root_module": {"resources": prior}}},
            "variables": {"relays_enabled": {"value": target}},
            "resource_changes": [{"address": address, "change": {"actions": actions}}]}
    with tempfile.TemporaryDirectory() as directory:
        path = pathlib.Path(directory) / "plan.json"
        path.write_text(json.dumps(plan))
        env = dict(os.environ, RELAYS_ENABLED=target)
        result = subprocess.run([sys.executable, "-c", match.group(1), str(path)], env=env, capture_output=True, text=True)
    if (result.returncode == 0) != accepted:
        raise AssertionError(f"{label}: exit {result.returncode}: {result.stderr}")
    passed += 1
    print(f"ok   [{label}]")

for address in on_deletes:
    policy_case(f"enable permits exact delete {address}", "off", "true", address, ["delete"], True)
    policy_case(f"opposite direction rejects {address}", "off", "false", address, ["delete"], False)
    policy_case(f"enable rejects replacement {address}", "off", "true", address, ["delete", "create"], False)
for address in off_deletes:
    policy_case(f"disable permits exact delete {address}", "relay", "false", address, ["delete"], True)
    policy_case(f"opposite direction rejects {address}", "relay", "true", address, ["delete"], False)
    policy_case(f"disable rejects replacement {address}", "relay", "false", address, ["create", "delete"], False)
for before, target in (("off", "true"), ("relay", "false")):
    for address in ("google_cloud_run_v2_service.accountd", "google_compute_backend_service.console",
                    "google_firestore_database.default", 'google_cloud_run_v2_service.relay["europe-west1"]'):
        policy_case(f"{before} rejects unrelated delete {address}", before, target, address, ["delete"], False)

def custom_plan_case(label, plan, target, accepted):
    global passed
    with tempfile.TemporaryDirectory() as directory:
        path = pathlib.Path(directory) / "plan.json"
        path.write_text(json.dumps(plan))
        result = subprocess.run([sys.executable, "-c", match.group(1), str(path)],
                                env=dict(os.environ, RELAYS_ENABLED=target), capture_output=True, text=True)
    if (result.returncode == 0) != accepted:
        raise AssertionError(f"{label}: {result.stderr}")
    passed += 1
    print(f"ok   [{label}]")

def make_plan(target, prior, changes):
    return {"variables": {"relays_enabled": {"value": target}},
            "prior_state": {"values": {"root_module": {"resources": prior}}},
            "resource_changes": changes}

off_delete = {"address": on_deletes[0], "change": {"actions": ["delete"]}}
relay_delete = {"address": off_deletes[0], "change": {"actions": ["delete"]}}
for prior in ([], [{"address": "google_compute_url_map.off[0]"}, {"address": "google_compute_url_map.relay[0]"}]):
    custom_plan_case("partial switch on remains recoverable", make_plan("true", prior, [off_delete]), "true", True)
    custom_plan_case("partial switch off remains recoverable", make_plan("false", prior, [relay_delete]), "false", True)
for field in ("previous_address", "deposed"):
    change = dict(off_delete, **{field: "other"})
    custom_plan_case(f"{field} delete rejected", make_plan("true", [], [change]), "true", False)
imported = {"address": on_deletes[0], "change": {"actions": ["create"], "importing": {"id": "other"}}}
custom_plan_case("import into exempt address rejected", make_plan("true", [], [imported]), "true", False)
custom_plan_case("import into opposite switch address rejected", make_plan("false", [], [imported]), "false", False)
region_import = {"address": 'google_cloud_run_v2_service.relay["us-central1"]',
                 "type": "google_cloud_run_v2_service", "name": "relay", "index": "us-central1",
                 "change": {"actions": ["create"], "importing": {"id": "other"}}}
custom_plan_case("import into new regional switch address rejected", make_plan("true", [], [region_import]), "true", False)
plan = make_plan("true", [], [])
plan["variables"]["relays_enabled"]["value"] = False
custom_plan_case("plan switch mismatch rejected", plan, "true", False)
custom_plan_case("noncanonical switch rejected", make_plan("false", [], []), "1", False)
# A variable set through TF_VAR_ is recorded as the text it was given; a default or tfvars value is
# a JSON boolean. Exactly those two spellings of the validated setting pass.
for target in ("true", "false"):
    other = "false" if target == "true" else "true"
    for label, value, accepted in (
        ("text", target, True), ("boolean", target == "true", True),
        ("opposite text", other, False), ("opposite boolean", other == "true", False),
        ("upper case text", target.upper(), False), ("number", int(target == "true"), False),
        ("missing", None, False),
    ):
        plan = make_plan(target, [], [])
        if value is None:
            del plan["variables"]["relays_enabled"]
        else:
            plan["variables"]["relays_enabled"]["value"] = value
        custom_plan_case(f"plan switch {label} for {target}", plan, target, accepted)
# Ask OpenTofu itself how it records the switch, so the fixtures cannot drift from the tool. Both
# CI jobs that run this file install OpenTofu first; elsewhere the case is reported as skipped.
tofu = shutil.which("tofu")
if tofu is None:
    if os.environ.get("GITHUB_ACTIONS") == "true":
        raise AssertionError("OpenTofu is required in CI for the live plan shape case")
    print("skip [live plan records the switch: OpenTofu is not installed]")
else:
    declaration = re.search(r'(?ms)^variable "relays_enabled" \{.*?^\}\n', (root / "infra/variables.tf").read_text())
    assert declaration, "relays_enabled declaration missing"
    for target in ("true", "false"):
        other = "false" if target == "true" else "true"
        with tempfile.TemporaryDirectory() as directory:
            (pathlib.Path(directory) / "main.tf").write_text(
                declaration.group(0) + 'output "relays_enabled" {\n  value = var.relays_enabled\n}\n')
            env = dict(os.environ, TF_VAR_relays_enabled=target, TF_IN_AUTOMATION="1")
            for arguments in (["init", "-input=false"], ["plan", "-input=false", "-no-color", "-out=tfplan"],
                              ["show", "-json", "tfplan"]):
                shown = subprocess.run([tofu, f"-chdir={directory}", *arguments], env=env,
                                       check=True, capture_output=True, text=True)
        plan = make_plan(target, [], [])
        plan["variables"] = json.loads(shown.stdout)["variables"]
        custom_plan_case(f"live plan records the switch for {target}", plan, target, True)
        custom_plan_case(f"live plan for {target} rejects the opposite setting", plan, other, False)
custom_plan_case("persistent log bucket delete rejected", make_plan("false", [], [
    {"address": "google_logging_project_bucket_config.relay_short[0]", "change": {"actions": ["delete"]}}
]), "false", False)
frontend = {"address": "google_compute_global_forwarding_rule.https[0]", "change": {"actions": ["create"]}}
alerts = [{"address": name} for name in (
    "google_monitoring_notification_channel.email[0]", "google_monitoring_alert_policy.relay_failed[0]",
    "google_monitoring_alert_policy.relay_5xx[0]", "google_monitoring_alert_policy.relay_restart_loop[0]",
    "google_monitoring_alert_policy.relay_429[0]",
)]
custom_plan_case("frontend without prior alerts rejected", make_plan("true", [], [frontend]), "true", False)
custom_plan_case("frontend with prior alerts accepted", make_plan("true", alerts, [frontend]), "true", True)
for missing in alerts:
    custom_plan_case(
        f"frontend without prior {missing['address']} rejected",
        make_plan("true", [item for item in alerts if item is not missing], [frontend]), "true", False,
    )
custom_plan_case("frontend and alert creation rejected", make_plan("true", alerts, [
    frontend, {"address": alerts[0]["address"], "change": {"actions": ["create"]}}
]), "true", False)
# The outside check and its policy exist only while relays are on, so a switch on creates them in
# the same plan as the frontend. They are not prerequisites, and that plan is accepted.
custom_plan_case("frontend with the outside check created beside it accepted", make_plan("true", alerts, [
    frontend,
    {"address": "google_monitoring_uptime_check_config.relay[0]", "change": {"actions": ["create"]}},
    {"address": "google_monitoring_alert_policy.relay_outside[0]", "change": {"actions": ["create"]}},
]), "true", True)

assemble = guard.named(guard.steps(workflow["jobs"]["deploy"]), "Assemble immutable OpenTofu inputs")["run"]
env_match = re.search(r"(?ms)<<'PY'\n(.*?)\n\s*PY", assemble)
assert env_match
keys = ("PROJECT_ID RELAY_IMAGE EXAMPLE_IMAGE ACCOUNTD_IMAGE CONSOLE_IMAGE DEPLOY_SHA PRIVATE_SOURCE_SHA "
        "BILLING_PRICE_IDS_VERSION DEPLOYMENT_ENVIRONMENT RELAY_IDENTITY_VERSION EXAMPLE_IDENTITY_VERSION "
        "RELAYS_ENABLED CLOUD_RUN_INGRESS MAX_INSTANCES_PER_REGION RELAY_REGION_ALLOWLIST ALERT_EMAIL").split()
with tempfile.TemporaryDirectory() as directory:
    output = pathlib.Path(directory) / "env"
    env = dict(os.environ, **{key: "value" for key in keys}, GITHUB_ENV=str(output))
    env["RELAY_REGION_ALLOWLIST"] = '[ "us-central1" ]'
    result = subprocess.run([sys.executable, "-c", env_match.group(1)], env=env, capture_output=True, text=True)
    assert result.returncode == 0 and 'TF_VAR_region_allowlist=["us-central1"]' in output.read_text()
    for key in keys:
        for char in ("\r", "\n"):
            output.unlink(missing_ok=True)
            bad = dict(env, **{key: "bad" + char + "INJECTED=value"})
            result = subprocess.run([sys.executable, "-c", env_match.group(1)], env=bad, capture_output=True, text=True)
            assert result.returncode != 0 and not output.exists(), key
passed += 1
print("ok   [runtime rejects CR and LF in every input before export]")

trusted = guard.named(guard.steps(workflow["jobs"]["deploy"]), "Prove trusted event and required configuration")["run"]
with tempfile.TemporaryDirectory() as directory:
    commands = pathlib.Path(directory) / "inputs"
    for switch in ("true", "false", "1", "TRUE", ""):
        values = dict(os.environ, REPOSITORY="hopmesh/hop", REF_NAME="refs/heads/main",
                      DEPLOY_SHA="a", DEPLOY_OPERATION="plan", EVENT_NAME="dispatch",
                      PROJECT_ID="a", RUNTIME_WIF_PROVIDER="a", RUNTIME_SERVICE_ACCOUNT="a",
                      RELAYS_ENABLED=switch, RELAY_IDENTITY_VERSION="1", EXAMPLE_IDENTITY_VERSION="1",
                      DEPLOYMENT_ENVIRONMENT="test", CLOUD_RUN_INGRESS="a", MAX_INSTANCES_PER_REGION="1",
                      RELAY_REGION_ALLOWLIST='["us-central1"]', ALERT_EMAIL="ops@example.test")
        result = subprocess.run(["bash", "-c", trusted], env=values, capture_output=True, text=True)
        assert (result.returncode == 0) == (switch in ("true", "false")), switch
passed += 1
print("ok   [only canonical relay switch values pass preflight]")

for switch in ("true", "false"):
    for address, accepted in (("configured", True), ("", False), (" \t", False)):
        values = dict(os.environ, REPOSITORY="hopmesh/hop", REF_NAME="refs/heads/main",
                      DEPLOY_SHA="a", DEPLOY_OPERATION="plan", EVENT_NAME="dispatch",
                      PROJECT_ID="a", RUNTIME_WIF_PROVIDER="a", RUNTIME_SERVICE_ACCOUNT="a",
                      RELAYS_ENABLED=switch, RELAY_IDENTITY_VERSION="1", EXAMPLE_IDENTITY_VERSION="1",
                      DEPLOYMENT_ENVIRONMENT="test", CLOUD_RUN_INGRESS="a", MAX_INSTANCES_PER_REGION="1",
                      RELAY_REGION_ALLOWLIST='["us-central1"]', ALERT_EMAIL=address)
        result = subprocess.run(["bash", "-c", trusted], env=values, capture_output=True, text=True)
        assert (result.returncode == 0) == accepted, (switch, accepted, result.stdout)
        assert accepted or result.stdout == "::error::the ALERT_EMAIL secret is not set\n", result.stdout
passed += 1
print("ok   [runtime requires a nonblank alert secret with relays on or off]")

probe = guard.named(guard.steps(workflow["jobs"]["deploy"]), guard.PROBE)["run"]
assert "--retry" not in probe, "the probe waits in its own bounded loops, not in curl's retry"
assert probe.count("attempt <= 60") == 2, "one bounded wait for the entry points, one for the relay"
probe_parsers = re.findall(r"(?ms)<<'PY'\n(.*?)\n\s*PY", probe)
assert len(probe_parsers) == 2, "the probe reads the relay identity, then the upgrade"
with tempfile.TemporaryDirectory() as directory:
    headers = pathlib.Path(directory) / "headers"
    for value, accepted in (("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", True), ("wrong", False), ("", False)):
        headers.write_text(f"HTTP/1.1 101 Switching Protocols\nSec-WebSocket-Accept: {value}\n")
        result = subprocess.run([sys.executable, "-c", probe_parsers[1], str(headers)])
        assert (result.returncode == 0) == accepted
passed += 1
print("ok   [websocket accept header checked and retries bounded]")

# Run the whole probe step against a fake curl. While the relay backend is not live, the load
# balancer sends the relay host to another service that answers /healthz with 200 and completes a
# WebSocket upgrade, so the step may pass only after the relay named itself. A listener swap leaves
# the fixed entry points failing the TLS handshake (curl exit 35) and then answering 404 (exit 22
# under -f) for minutes, so the step must keep trying each of them and give up after 60 tries.
fake_curl = r'''#!/bin/bash
url="${@: -1}"
dump=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  if [ "${args[$i]}" = "-D" ]; then dump="${args[$((i + 1))]}"; fi
done
printf '%s\n' "$url" >> "$CALLS_LOG"
case "$url" in
  https://relay.hopme.sh/healthz)
    count=0
    if [ -f "$COUNT_FILE" ]; then read -r count < "$COUNT_FILE"; fi
    count=$((count + 1))
    printf '%s\n' "$count" > "$COUNT_FILE"
    case "$SCENARIO" in
      relay) if [ "$count" -le 2 ]; then kind=other; elif [ "$count" -eq 3 ]; then kind=notready; else kind=relay; fi ;;
      other) kind=other ;;
      impostor) kind=impostor ;;
      twice) kind=twice ;;
      notready) kind=notready ;;
      down) exit 7 ;;
    esac
    case "$kind" in
      other) printf 'HTTP/2 200\r\ncontent-type: text/plain\r\n\r\n' > "$dump"; printf 200 ;;
      impostor) printf 'HTTP/2 200\r\nx-hop-service: hop-example\r\n\r\n' > "$dump"; printf 200 ;;
      twice) printf 'HTTP/2 200\r\nx-hop-service: hop-relayd\r\nx-hop-service: other\r\n\r\n' > "$dump"; printf 200 ;;
      notready) printf 'HTTP/2 503\r\nx-hop-service: hop-relayd\r\n\r\n' > "$dump"; printf 503 ;;
      relay) printf 'HTTP/2 200\r\nX-Hop-Service: hop-relayd\r\n\r\n' > "$dump"; printf 200 ;;
    esac ;;
  https://relay.hopme.sh/)
    printf 'HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: %s\r\n\r\n' "$ACCEPT" > "$dump"; printf 101 ;;
  https://example.hopme.sh/.well-known/hop|https://dashboard.hopme.sh/)
    seen="$(awk -v url="$url" '$0 == url { n++ } END { print n + 0 }' "$CALLS_LOG")"
    case "$url" in
      https://example.hopme.sh/*) failures="${EXAMPLE_FAILURES:-0}" ;;
      *) failures="${DASHBOARD_FAILURES:-0}" ;;
    esac
    # The first half of the failures are handshake errors, the rest are 404 under -f.
    if [ "$seen" -le $((failures / 2)) ]; then exit 35; fi
    if [ "$seen" -le "$failures" ]; then exit 22; fi
    exit 0 ;;
  *) exit 0 ;;
esac
'''
GOOD_ACCEPT = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
NO_RELAY = "::error::the relay did not answer at its public address"
with tempfile.TemporaryDirectory(prefix="runtime-probe-") as directory:
    directory = pathlib.Path(directory)
    (directory / "curl").write_text(fake_curl)
    (directory / "curl").chmod(0o755)
    (directory / "sleep").write_text("#!/bin/bash\nexit 0\n")
    (directory / "sleep").chmod(0o755)
    calls_log = directory / "calls.log"
    count_file = directory / "count"
    for mode, relays, scenario, accept, accepted, message, health_calls, upgrade_calls in (
        ("relay after the default backend and a not ready reply", "true", "relay", GOOD_ACCEPT, True, "", 4, 1),
        ("another service answers", "true", "other", GOOD_ACCEPT, False, NO_RELAY, 60, 0),
        ("another service names itself", "true", "impostor", GOOD_ACCEPT, False, NO_RELAY, 60, 0),
        ("two identity headers", "true", "twice", GOOD_ACCEPT, False, NO_RELAY, 60, 0),
        ("relay never ready", "true", "notready", GOOD_ACCEPT, False, NO_RELAY, 60, 0),
        ("relay address down", "true", "down", GOOD_ACCEPT, False, NO_RELAY, 60, 0),
        ("relay with a wrong upgrade answer", "true", "relay", "wrong", False, "::error::relay WebSocket upgrade failed", 4, 5),
        ("relays off", "false", "other", GOOD_ACCEPT, True, "", 0, 0),
    ):
        calls_log.write_text("")
        count_file.unlink(missing_ok=True)
        env = dict(os.environ, PATH=f"{directory}:{os.environ['PATH']}", RUNNER_TEMP=str(directory),
                   RELAYS_ENABLED=relays, SCENARIO=scenario, ACCEPT=accept,
                   CALLS_LOG=str(calls_log), COUNT_FILE=str(count_file))
        result = subprocess.run(["bash", "-c", probe], env=env, capture_output=True, text=True)
        output = result.stdout + result.stderr
        calls = calls_log.read_text().split()
        if (result.returncode == 0) != accepted or message not in output:
            raise AssertionError(f"probe {mode}: exit {result.returncode}: {output}")
        if calls[:2] != ["https://example.hopme.sh/.well-known/hop", "https://dashboard.hopme.sh/"]:
            raise AssertionError(f"probe {mode}: the fixed entry points were not probed first: {calls[:2]}")
        if calls.count("https://relay.hopme.sh/healthz") != health_calls or calls.count("https://relay.hopme.sh/") != upgrade_calls:
            raise AssertionError(f"probe {mode}: unexpected relay calls: {calls[2:]}")
        if upgrade_calls and health_calls and calls.index("https://relay.hopme.sh/") < len(calls) - upgrade_calls:
            raise AssertionError(f"probe {mode}: the upgrade ran before the relay named itself")
        passed += 1
        print(f"ok   [probe {mode}]")
    EXAMPLE = "https://example.hopme.sh/.well-known/hop"
    DASHBOARD = "https://dashboard.hopme.sh/"
    for mode, example_failures, dashboard_failures, accepted, message, example_calls, dashboard_calls in (
        ("entry points answer after a listener swap", 16, 3, True, "", 17, 4),
        ("entry points answer on the last try", 59, 59, True, "", 60, 60),
        ("example never answers", 60, 0, False, f"::error::{EXAMPLE} did not answer", 60, 0),
        ("dashboard never answers", 0, 60, False, f"::error::{DASHBOARD} did not answer", 1, 60),
    ):
        calls_log.write_text("")
        count_file.unlink(missing_ok=True)
        env = dict(os.environ, PATH=f"{directory}:{os.environ['PATH']}", RUNNER_TEMP=str(directory),
                   RELAYS_ENABLED="false", SCENARIO="other", ACCEPT=GOOD_ACCEPT,
                   CALLS_LOG=str(calls_log), COUNT_FILE=str(count_file),
                   EXAMPLE_FAILURES=str(example_failures), DASHBOARD_FAILURES=str(dashboard_failures))
        result = subprocess.run(["bash", "-c", probe], env=env, capture_output=True, text=True)
        output = result.stdout + result.stderr
        calls = calls_log.read_text().split()
        if (result.returncode == 0) != accepted or message not in output:
            raise AssertionError(f"probe {mode}: exit {result.returncode}: {output}")
        if calls.count(EXAMPLE) != example_calls or calls.count(DASHBOARD) != dashboard_calls:
            raise AssertionError(f"probe {mode}: unexpected entry point calls: example {calls.count(EXAMPLE)}, dashboard {calls.count(DASHBOARD)}")
        if DASHBOARD in calls and calls.index(DASHBOARD) < calls.count(EXAMPLE):
            raise AssertionError(f"probe {mode}: the dashboard was probed before the example endpoint answered")
        passed += 1
        print(f"ok   [probe {mode}]")

# Execute the inline parser against gcloud's real JSON array shape and a stale REST envelope.
workflow = guard.load(root / ".github/workflows/runtime-deploy.yml")
deploy_steps = guard.steps(workflow["jobs"]["deploy"])
price_run = guard.named(deploy_steps, "Resolve the highest enabled billing price id version")["run"]
match = re.search(r"(?ms)<<'PY'\n(.*?)\n\s*PY", price_run)
assert match, "price version parser heredoc not found"
parser = match.group(1)
with tempfile.TemporaryDirectory() as directory:
    fixture = pathlib.Path(directory) / "versions.json"
    fixture.write_text(json.dumps([
        {"name": "projects/hop-mesh/secrets/hop-billing-price-ids/versions/2"},
        {"name": "projects/hop-mesh/secrets/hop-billing-price-ids/versions/7"},
    ]))
    result = subprocess.run([sys.executable, "-", str(fixture)], input=parser, text=True, capture_output=True)
    assert result.returncode == 0 and result.stdout.strip() == "7", result
    passed += 1
    print("ok   [gcloud price version array parsed]")
    fixture.write_text(json.dumps({"versions": []}))
    result = subprocess.run([sys.executable, "-", str(fixture)], input=parser, text=True, capture_output=True)
    assert result.returncode != 0 and "not a JSON array" in result.stderr, result
    passed += 1
    print("ok   [stale REST price envelope rejected]")


IMAGE_DIGESTS = {
    "hop-relayd": "sha256:" + ("1" * 64),
    "hop-example": "sha256:" + ("2" * 64),
    "hop-accountd": "sha256:" + ("3" * 64),
    "hop-console": "sha256:" + ("4" * 64),
}
DEPLOY_SHA = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()
PUBLIC_STEP = "Build and push public relay and example images first"
PRIVATE_STEP = "Build and push pinned account and console images"
DOCKER_STUB = r"""#!/usr/bin/env bash
set -euo pipefail
cmd="${1:-}"
if [ -n "${DOCKER_CALLS:-}" ]; then printf '%s %s\n' "$cmd" "$*" >> "$DOCKER_CALLS"; fi
shift || true
case "$cmd" in
  build)
    tag=""
    prev=""
    for arg in "$@"; do
      if [ "$prev" = "-t" ]; then
        tag="$arg"
      fi
      prev="$arg"
    done
    if [ -z "$tag" ]; then
      echo "docker stub: build missing -t" >&2
      exit 1
    fi
    # Dockerfile path (-f) and context are ignored. Progress goes to stdout, as docker does.
    printf '%s\n' \
      "#1 [internal] load build definition from Dockerfile" \
      "#1 transferring dockerfile: 123B done" \
      "#2 [internal] load metadata for docker.io/library/debian:bookworm" \
      "Successfully tagged ${tag}"
    ;;
  push)
    ref="${1:-}"
    if [ -z "$ref" ]; then
      echo "docker stub: push missing ref" >&2
      exit 1
    fi
    name="${ref##*/}"
    name="${name%%:*}"
    case "$name" in
__DIGEST_ARMS__
      *) echo "docker stub: unknown image ${name}" >&2; exit 1 ;;
    esac
    if [ "${DOCKER_PUSH_FAIL:-}" = "1" ]; then
      printf '%s\n' \
        "The push refers to repository [${ref%:*}]" \
        "9e318e74be6d: Preparing" \
        "9e318e74be6d: Pushing" \
        "error: failed to push ${ref}"
      exit 1
    fi
    printf '%s\n' \
      "The push refers to repository [${ref%:*}]" \
      "9e318e74be6d: Preparing" \
      "9e318e74be6d: Pushed" \
      "${ref}: digest: ${digest} size: 1234"
    ;;
  *)
    echo "docker stub: unsupported command: ${cmd}" >&2
    exit 1
    ;;
esac
"""


def image_ref(name: str) -> str:
    return f"us-central1-docker.pkg.dev/hop-mesh/hop/{name}@{IMAGE_DIGESTS[name]}"


def step_run(workflow_path: pathlib.Path, name: str) -> str:
    loaded = yaml.load(workflow_path.read_text(encoding="utf-8"), Loader=yaml.BaseLoader)
    if not isinstance(loaded, dict):
        raise AssertionError(f"workflow is not a mapping: {workflow_path}")
    steps = loaded.get("jobs", {}).get("deploy", {}).get("steps", [])
    found = [step for step in steps if isinstance(step, dict) and step.get("name") == name]
    if len(found) != 1:
        raise AssertionError(f"expected one step named {name!r}, got {len(found)}")
    run = found[0].get("run")
    if not isinstance(run, str) or not run.strip():
        raise AssertionError(f"step {name!r} has no run script")
    return run


def assert_exact_output(label: str, actual: str, expected: list[str]) -> None:
    rendered = "\n".join(expected) + "\n"
    if actual == rendered:
        return
    note = ""
    if "Preparing" in actual or "9e318e74be6d:" in actual:
        note = "docker progress leaked into GITHUB_OUTPUT (multi-line output)\n"
    raise AssertionError(
        f"{label}: GITHUB_OUTPUT is not exactly the single-line image refs\n"
        f"{note}"
        f"--- expected ---\n{rendered}"
        f"--- actual ---\n{actual}"
        f"--- end ---"
    )


def execute_image_step(script: str, *, push_fail: bool, cwd=root, deploy_sha=DEPLOY_SHA, record=None) -> tuple[int, str, str, str, dict[str, str]]:
    arms = "\n".join(
        f'      {name}) digest="{digest}" ;;'
        for name, digest in IMAGE_DIGESTS.items()
    )
    with tempfile.TemporaryDirectory(prefix="runtime-deploy-image-") as directory_name:
        directory = pathlib.Path(directory_name)
        bin_dir = directory / "bin"
        bin_dir.mkdir()
        stub = bin_dir / "docker"
        stub.write_text(DOCKER_STUB.replace("__DIGEST_ARMS__", arms))
        stub.chmod(0o755)
        logs = directory / "logs"
        logs.mkdir()
        output = directory / "github_output"
        output.write_text("")
        # The workflow hard-codes /tmp/*.log. Remap only the executed copy so parallel runs do not collide.
        isolated = script.replace("/tmp/", f"{logs}/")
        env = os.environ.copy()
        env["PATH"] = f"{bin_dir}{os.pathsep}{env.get('PATH', '')}"
        env["AR_REGION"] = "us-central1"
        env["PROJECT_ID"] = "hop-mesh"
        env["DEPLOY_SHA"] = deploy_sha
        env["GITHUB_OUTPUT"] = str(output)
        env["RUNNER_TEMP"] = str(directory)
        env["DOCKER_CALLS"] = str(logs / "docker-calls")
        (directory / "runtime-outputs.json").write_text(json.dumps(record or {}))
        env.pop("DOCKER_PUSH_FAIL", None)
        if push_fail:
            env["DOCKER_PUSH_FAIL"] = "1"
        result = subprocess.run(
            ["bash", "-c", isolated],
            env=env,
            cwd=cwd,
            capture_output=True,
            text=True,
        )
        captured = {
            path.name: path.read_text(encoding="utf-8", errors="replace")
            for path in logs.iterdir()
            if path.is_file()
        }
        return result.returncode, output.read_text(encoding="utf-8"), result.stdout, result.stderr, captured


probe = subprocess.run(["bash", "-c", "shopt -s inherit_errexit"], capture_output=True, text=True)
if probe.returncode != 0:
    raise AssertionError(f"bash on PATH cannot inherit_errexit: {probe.stderr}")
if len(DEPLOY_SHA) != 40 or any(char not in "0123456789abcdef" for char in DEPLOY_SHA):
    raise AssertionError(f"DEPLOY_SHA must be 40 hex chars, got {DEPLOY_SHA!r}")

workflow_path = root / ".github/workflows/runtime-deploy.yml"
public_run = step_run(workflow_path, PUBLIC_STEP)
private_run = step_run(workflow_path, PRIVATE_STEP)

code, output, _stdout, stderr, _logs = execute_image_step(public_run, push_fail=False)
if code != 0:
    raise AssertionError(f"public image step failed on a successful push\nstdout:\n{_stdout}\nstderr:\n{stderr}")
assert_exact_output(
    "public images",
    output,
    [f"relay={image_ref('hop-relayd')}", f"example={image_ref('hop-example')}"],
)
if "9e318e74be6d: Preparing" not in stderr or "9e318e74be6d: Pushed" not in stderr:
    raise AssertionError(f"public image progress was silenced; it must stay on stderr\nstderr:\n{stderr}")
passed += 1
print("ok   [public image refs are single-line and progress stays visible]")

code, output, _stdout, stderr, _logs = execute_image_step(private_run, push_fail=False)
if code != 0:
    raise AssertionError(f"private image step failed on a successful push\nstdout:\n{_stdout}\nstderr:\n{stderr}")
assert_exact_output(
    "private images",
    output,
    [f"accountd={image_ref('hop-accountd')}", f"console={image_ref('hop-console')}"],
)
if "Preparing" in stderr or "digest:" in stderr or "Successfully tagged" in stderr:
    raise AssertionError(f"private image step leaked build output\nstderr:\n{stderr}")
passed += 1
print("ok   [private image refs are single-line and output stays withheld]")

code, output, _stdout, stderr, logs = execute_image_step(public_run, push_fail=True)
push_ran = "9e318e74be6d: Preparing" in logs.get("relay-push.log", "") or "9e318e74be6d: Preparing" in stderr
if not push_ran:
    raise AssertionError(
        "public push-fail case did not run docker push; non-zero exit would not prove the failure path\n"
        f"stderr:\n{stderr}\nlogs:{sorted(logs)}"
    )
if code == 0 or "relay=" in output or "example=" in output:
    raise AssertionError(
        "public image step must exit non-zero and write no relay= or example= line when docker push fails\n"
        f"exit={code}\nGITHUB_OUTPUT:\n{output}\nstderr:\n{stderr}"
    )
passed += 1
print("ok   [public image step fails closed when docker push fails]")

# A fresh repository makes the real step compare a site-only commit to the applied record.
with tempfile.TemporaryDirectory(prefix="runtime-image-git-") as name:
    fixture = pathlib.Path(name)
    (fixture / "tools").mkdir()
    for filename in ("runtime-rollout.py", "runtime-images.json"):
        (fixture / "tools" / filename).write_bytes((root / "tools" / filename).read_bytes())
    def fixture_git(*args):
        return subprocess.check_output(["git", *args], cwd=fixture, text=True, stderr=subprocess.PIPE).strip()
    fixture_git("init", "-q")
    fixture_git("config", "user.email", "test@example.invalid")
    fixture_git("config", "user.name", "Runtime Test")
    fixture_git("add", ".")
    fixture_git("commit", "-qm", "image inputs")
    recorded = fixture_git("rev-parse", "HEAD")
    (fixture / "site.txt").write_text("site only\n")
    fixture_git("add", "site.txt")
    fixture_git("commit", "-qm", "site change")
    tip = fixture_git("rev-parse", "HEAD")
    record = {"drift_inputs": {"value": {"deployment_source_sha": recorded,
              "relay_image": image_ref("hop-relayd"), "example_image": image_ref("hop-example")}}}
    def assert_kept(script):
        code, output, _, stderr, logs = execute_image_step(script, push_fail=False, cwd=fixture, deploy_sha=tip, record=record)
        calls = logs.get("docker-calls", "")
        return code == 0 and f"relay={image_ref('hop-relayd')}\n" in output and "hop-relayd" not in calls
    if not assert_kept(public_run):
        raise AssertionError("site-only deploy did not keep the recorded relay without docker")
    broken = re.sub(r'(?m)^  local kept\n  kept=.*\n  if \[ -n "\$kept" \].*\n', "", public_run)
    if broken == public_run or assert_kept(broken):
        raise AssertionError("site-only regression check did not reject removed keep lines")
    passed += 1
    print(f"ok   [site-only deploy keeps relay; removed keep lines fail] relay={image_ref('hop-relayd')} docker(hop-relayd)=0")

print(f"runtime deploy guard tests passed: {passed}")
PY
