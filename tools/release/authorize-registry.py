#!/usr/bin/env python3
"""Authorize a version tag and select its canonical native artifact run."""
import argparse
import json
import os
import re
import subprocess
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SHA = re.compile(r"^[0-9a-f]{40}$")
TAG = re.compile(r"^v(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)$")
FIRST_RAIL_VERSION = (0, 0, 4)
REPOSITORY = "hopmesh/hop"


class AuthorizationError(RuntimeError):
    pass


def run(*args):
    result = subprocess.run(args, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    if result.returncode:
        raise AuthorizationError(f"{args[0]} failed: {result.stderr.decode('utf-8', 'replace').strip()}")
    return result.stdout


def api(path):
    return json.loads(run("gh", "api", path))


def validate_event(env, event):
    ref = env.get("GITHUB_REF", "")
    tag = ref.removeprefix("refs/tags/")
    sha = env.get("GITHUB_SHA", "")
    if (env.get("GITHUB_ACTIONS") != "true" or env.get("GITHUB_REPOSITORY") != REPOSITORY
        or env.get("GITHUB_EVENT_NAME") != "push" or env.get("GITHUB_REF_PROTECTED") != "true"
        or not ref.startswith("refs/tags/") or not TAG.fullmatch(tag) or not SHA.fullmatch(sha)
        or event.get("repository", {}).get("full_name") != REPOSITORY
        or event.get("ref") != ref or event.get("after") != sha or event.get("before") != "0" * 40
        or event.get("created") is not True or event.get("deleted") is not False
        or event.get("forced") is not False):
        raise AuthorizationError("event is not a new protected canonical version tag")
    return tag, sha


def validate_environment(environment, policies):
    policy = environment.get("deployment_branch_policy") or {}
    entries = policies.get("branch_policies")
    rules = environment.get("protection_rules", [])
    if (environment.get("name") != "registry" or not policy.get("custom_branch_policies")
        or policy.get("protected_branches") or not isinstance(entries, list)
        or policies.get("total_count") != len(entries) or len(entries) != 1
        or entries[0].get("name") != "v*" or entries[0].get("type") != "tag"
        or not isinstance(rules, list)
        or any(rule.get("type") in ("required_reviewers", "wait_timer") for rule in rules)):
        raise AuthorizationError("registry environment must admit only v* tags without review or wait gates")


def require_registry_ready(reader):
    environment = reader(f"/repos/{REPOSITORY}/environments/registry")
    policies = reader(f"/repos/{REPOSITORY}/environments/registry/deployment-branch-policies?per_page=100")
    validate_environment(environment, policies)


def select_native(response, sha):
    runs = response.get("workflow_runs")
    if not isinstance(runs, list) or response.get("total_count") != len(runs):
        raise AuthorizationError("native artifact run list is incomplete")
    candidates = [item for item in runs if item.get("head_sha") == sha
                  and item.get("head_branch") == "main" and item.get("event") == "push"
                  and item.get("path") == ".github/workflows/native-artifacts.yml"
                  and item.get("display_title") == f"Native artifacts for {sha}"
                  and item.get("status") == "completed" and item.get("conclusion") == "success"]
    if len(candidates) != 1:
        raise AuthorizationError(f"expected one successful native run for source, found {len(candidates)}")
    result = candidates[0]
    if not isinstance(result.get("id"), int) or result["id"] < 1 or not isinstance(result.get("run_attempt"), int) or result["run_attempt"] < 1:
        raise AuthorizationError("native run identity is invalid")
    return result


def recorded_native(tag, sha):
    try:
        release = api(f"/repos/{REPOSITORY}/releases/tags/{tag}")
    except AuthorizationError as error:
        raise AuthorizationError(f"public release record is not yet readable; retry after stage 1 publishes: {error}") from error
    if not isinstance(release, dict) or not isinstance(release.get("body"), str):
        raise AuthorizationError("public release record is malformed")
    body = release["body"]
    matches = re.findall(r"<!-- hop-release-record\r?\n([^\r\n]+)\r?\n-->", body)
    if (release.get("tag_name") != tag or release.get("draft") is not False
        or release.get("target_commitish") != sha
        or len(matches) != 1 or body.count("hop-release-record") != 1):
        raise AuthorizationError("public release record is missing or does not match the tag")
    def unique_pairs(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise AuthorizationError(f"release record duplicates {key}")
            result[key] = value
        return result
    record = json.loads(matches[0], object_pairs_hook=unique_pairs)
    if (not isinstance(record, dict) or type(record.get("schema")) is not int or record["schema"] != 1
        or record.get("version") != tag[1:] or record.get("source_sha") != sha
        or type(record.get("native_run_id")) is not int or record["native_run_id"] < 1
        or type(record.get("native_run_attempt")) is not int or record["native_run_attempt"] < 1):
        raise AuthorizationError("public release record has an invalid native identity")
    run_id, attempt = record["native_run_id"], record["native_run_attempt"]
    native = api(f"/repos/{REPOSITORY}/actions/runs/{run_id}/attempts/{attempt}")
    select_native({"total_count": 1, "workflow_runs": [native]}, sha)
    if native["id"] != run_id or native["run_attempt"] != attempt:
        raise AuthorizationError("recorded native attempt does not match GitHub")
    return native


def authorize(env):
    event = json.loads(Path(env["GITHUB_EVENT_PATH"]).read_text(encoding="utf-8"))
    tag, sha = validate_event(env, event)
    if tuple(map(int, tag[1:].split("."))) < FIRST_RAIL_VERSION:
        print(f"{tag} predates the canonical release rail; skipping")
        return {"eligible": "false", "source_sha": sha, "version": tag[1:]}
    ref = api(f"/repos/{REPOSITORY}/git/ref/tags/{tag}").get("object", {})
    if ref.get("type") != "commit" or ref.get("sha") != sha:
        raise AuthorizationError("canonical tag no longer points directly to the event source")
    require_registry_ready(api)
    comparison = api(f"/repos/{REPOSITORY}/compare/{sha}...main")
    if (comparison.get("status") not in ("ahead", "identical")
        or comparison.get("merge_base_commit", {}).get("sha") != sha):
        raise AuthorizationError("tagged source is not reachable from canonical main")
    if run("git", "rev-parse", "HEAD^{commit}").decode().strip() != sha:
        raise AuthorizationError("checkout is not the tagged source")
    workspace = tomllib.loads((ROOT / "Cargo.toml").read_text(encoding="utf-8"))
    if workspace["workspace"]["package"]["version"] != tag[1:]:
        raise AuthorizationError("tag differs from workspace version")
    native = recorded_native(tag, sha)
    return {"eligible": "true", "source_sha": sha, "version": tag[1:], "native_run_id": native["id"],
            "native_run_attempt": native["run_attempt"]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    result = authorize(os.environ)
    if not args.dry_run:
        output = os.environ.get("GITHUB_OUTPUT")
        if not output:
            raise AuthorizationError("GITHUB_OUTPUT is required")
        with open(output, "a", encoding="utf-8") as handle:
            for key, value in result.items():
                handle.write(f"{key}={value}\n")
    print(f"authorized {result['source_sha']} at version {result['version']}")


if __name__ == "__main__":
    try:
        main()
    except (AuthorizationError, OSError, ValueError, KeyError, json.JSONDecodeError) as error:
        raise SystemExit(f"registry authorization rejected: {error}") from error
