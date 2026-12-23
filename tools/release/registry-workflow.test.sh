#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
python3 - "$root" <<'PY'
import importlib.util
import re
import sys
from pathlib import Path
root = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("authority", root / "tools/artifact-publication-guard.py")
authority = importlib.util.module_from_spec(spec)
spec.loader.exec_module(authority)
guard_spec = importlib.util.spec_from_file_location("execution_guard", root / "tools/executable-reference-guard.py")
execution_guard = importlib.util.module_from_spec(guard_spec)
guard_spec.loader.exec_module(execution_guard)
text = (root / ".github/workflows/release.yml").read_text()

def check(workflow):
    errors = []
    execution_guard.scan_release_authority(Path(".github/workflows/release.yml"), workflow, errors)
    assert not errors, errors
    jobs = dict(authority.jobs(workflow))
    assert "authorize-ci" in jobs
    assert "tools/native-artifacts.py authorize-ci --source-sha" in jobs["authorize-ci"]
    assert "tools/release/authorize-registry.py" in jobs["authorize-ci"]
    for registry in ("npm", "react-native", "pypi", "rubygems", "hex", "pubdev", "crates"):
        job = jobs[registry]
        assert "authorize-ci" in authority.needs_of(job)
        assert f"build-{registry}" in authority.needs_of(job)
        assert "environment: registry" in job
        assert "actions/download-artifact@" in job
        assert "tools/release-artifact.py verify" in job
        assert f"tools/release/registry.py {registry} " in job
    assert set(("npm", "react-native", "pypi", "rubygems", "hex", "pubdev", "crates")) <= authority.needs_of(jobs["verify"])
    # One job can write to the repository, and it attests the file before anyone can download it.
    assert re.search(r"(?m)^permissions:\n  contents: read$", workflow), "workflow default can write"
    for line in workflow.splitlines():
        if re.match(r"""^(?:|    )['"]?permissions['"]?\s*:""", line):
            assert re.fullmatch(r"(?:permissions:|    permissions:)\s*(?:#.*)?", line), f"permissions must be a block mapping: {line}"
    for name, body in jobs.items():
        if name != "react-native":
            permission = re.search(r"(?m)^    permissions:\s*\n((?:      [^\n]*\n)*)", body)
            if permission:
                writes = re.findall(r"""(?m)^      ([\w-]+):\s*['"]?write['"]?\s*(?:#.*)?$""", permission.group(1))
                assert all(key == "id-token" for key in writes), f"{name} has unauthorized write permissions: {writes}"
    steps = re.split(r"(?m)^      - (?=(?:name|uses|run|id):)", jobs["react-native"])[1:]
    attest = next((i for i, step in enumerate(steps) if "uses: actions/attest-build-provenance@" in step), -1)
    attach = next((i for i, step in enumerate(steps) if "tools/release/registry.py react-native " in step), -1)
    assert attest >= 0 and attach == attest + 1, "attestation must directly precede attachment"
    for step in (steps[attest], steps[attach]):
        assert not re.search(r"(?m)^        (?:if|continue-on-error):", step), "attestation and attachment cannot be conditional or ignored"
    assert re.search(r"(?m)^          subject-path: \$\{\{ runner\.temp \}\}/release/hop-mesh-react-native-\$\{\{ needs\.authorize-ci\.outputs\.version \}\}\.tgz$", steps[attest]), "attestation subject differs"
    assert "tools/release/public-bundle.py" in jobs["verify"]
    assert "tools/native-artifacts.py download-github" not in jobs["verify"]
    commands = [line.strip() for line in jobs["verify"].splitlines()
                if line.strip().startswith("bash sdk/go/acceptance/run.sh")]
    assert commands == [
        'bash sdk/go/acceptance/run.sh --version "v$VERSION" --relay-bin "$PWD/target/debug/hop-relayd"'
    ], f"unexpected Go acceptance command: {commands}"

check(text)
for original, broken in (
    ("needs: [authorize-ci, build-npm]", "needs: [build-npm]"),
    ("needs: [authorize-ci, build-react-native]", "needs: [build-react-native]"),
    ("permissions:\n  contents: read\n", "permissions:\n  contents: write\n"),
    ("  build-react-native:\n", "  build-react-native:\n    permissions:\n      contents: write\n"),
    ("  build-react-native:\n", "  build-react-native:\n    permissions: write-all\n"),
    ("  build-react-native:\n", "  build-react-native:\n    permissions: {contents: write}\n"),
    ("  build-react-native:\n", "  build-react-native:\n    permissions:\n      actions: write\n"),
    ("      - name: Attest the React Native package\n", "      - name: Attest the React Native package\n        if: false\n"),
    ("      - name: Attest the React Native package\n", "      - name: Attest the React Native package\n        continue-on-error: true\n"),
    ("      - name: Attach React Native package to the release if absent\n",
     "      - name: Attach React Native package to the release if absent\n        if: false\n"),
    ("      - name: Attach React Native package to the release if absent\n",
     "      - name: Attach React Native package to the release if absent\n        continue-on-error: true\n"),
    ("      - name: Attach React Native package to the release if absent\n",
     "      - name: Intervening step\n        run: echo intervening\n      - name: Attach React Native package to the release if absent\n"),
    ("subject-path: ${{ runner.temp }}/release/hop-mesh-react-native-${{ needs.authorize-ci.outputs.version }}.tgz",
     "subject-path: ${{ runner.temp }}/release/other.tgz"),
    ("uses: actions/attest-build-provenance@", "uses: actions/missing@"),
    ("environment: registry", "environment: release"),
    ("tools/release-artifact.py verify", "tools/release-artifact.py missing"),
    ('run: python3 tools/native-artifacts.py authorize-ci --source-sha "$SOURCE_SHA"',
     '# run: python3 tools/native-artifacts.py authorize-ci --source-sha "$SOURCE_SHA"'),
    ("  npm:\n    needs: [authorize-ci, build-npm]\n    if: ${{ needs.authorize-ci.outputs.eligible == 'true' }}",
     "  npm:\n    needs: [authorize-ci, build-npm]\n    if: ${{ always() }}"),
    ('--relay-bin "$PWD/target/debug/hop-relayd"', '--relay-bin "$PWD/target/debug/hop-relayd" --source-sha "$SOURCE_SHA"'),
    ('--relay-bin "$PWD/target/debug/hop-relayd"', '--relay-bin "$PWD/target/debug/hop-relayd" --in-tree'),
):
    changed = text.replace(original, broken, 1)
    assert changed != text
    try:
        check(changed)
    except AssertionError:
        pass
    else:
        raise AssertionError(f"workflow check failed to reject {original}")
# The build half is one shared action, and CI rehearses it. Each registry's build job in release.yml
# and its `release-build-*` job in ci.yml run .github/actions/release-build, so a toolchain pin with
# no build for the runner, or a build command that fails, reddens a pull request before a tag runs it
# for the first time. v0.0.4 could not ship to PyPI or pub.dev for want of this.
BUILT = ("npm", "pypi", "rubygems", "hex", "pubdev", "crates")
# The change filter that selects each rehearsal besides `full`. A rehearsal behind another package's
# filter never runs for its own package's changes.
FILTER = {"npm": "sdk_node", "pypi": "sdk_python", "rubygems": "sdk_ruby", "hex": "sdk_elixir",
          "pubdev": "sdk_flutter", "crates": "crates_package"}
CHECKOUT = "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1"
FILE_CHECK = ('run: python3 tools/release/registry.py "$PACKAGE" --version "$VERSION" '
              '--directory "$RUNNER_TEMP/release" --check-files')
OWN_RECIPE = re.compile(
    r"uses: (?:actions/setup-(?:node|python|go)|ruby/setup-ruby|erlef/setup-beam)@|"
    r"npm pack|python3? -m build|gem build|build-hex-package\.sh|dart pub|crates-publish\.py|dartsdk-")
ci_text = (root / ".github/workflows/ci.yml").read_text()
action_text = (root / ".github/actions/release-build/action.yml").read_text()
rehearsal_text = (root / ".github/actions/release-rehearsal/action.yml").read_text()

def runner(job):
    match = re.search(r"(?m)^    runs-on: (.+)$", job)
    assert match, "job has no runner"
    return match.group(1).strip()

def check_rehearsal(release, ci, action, rehearsal):
    release_jobs, ci_jobs = dict(authority.jobs(release)), dict(authority.jobs(ci))
    gate = re.search(r"(?m)^    needs:\n((?:      - \S+\n)+)", ci_jobs["gate"])
    assert gate, "the CI gate lists no dependencies"
    runners = set()
    for registry in BUILT:
        job = release_jobs[f"build-{registry}"]
        step = ("      - uses: ./.github/actions/release-build\n        with:\n"
                f"          package: {registry}\n"
                "          version: ${{ needs.authorize-ci.outputs.version }}\n")
        assert step in job, f"build-{registry} does not run the shared build action for its own package"
        assert not OWN_RECIPE.search(job), f"build-{registry} carries its own toolchain pin or build command"
        assert f"      if: inputs.package == '{registry}'\n" in action, f"the build action has no steps for {registry}"
        runners.add(runner(job))
        # The same package is rehearsed in CI: same runner, the wrapper action, no way to fail open.
        practice = ci_jobs.get(f"release-build-{registry}")
        assert practice, f"CI has no rehearsal job for {registry}"
        assert runner(practice) == runner(job), f"the {registry} rehearsal does not use the release build runner"
        assert (f"      - uses: ./.github/actions/release-rehearsal\n        with:\n          package: {registry}\n"
                in practice), f"the {registry} rehearsal does not run the rehearsal action for its own package"
        assert not re.search(r"(?m)^        (?:if|continue-on-error):", practice), \
            f"the {registry} rehearsal has a step that can skip or fail open"
        assert (f"    if: needs.changes.outputs.full == 'true' || needs.changes.outputs.{FILTER[registry]} == 'true'\n"
                in practice), f"the {registry} rehearsal is not selected by `full` and its own package's filter"
        # The rehearsal job is a checkout and the wrapper action. A toolchain step of its own would
        # hide a broken pin in the shared recipe.
        used = re.findall(r"(?m)^      - (?:name|uses|run|id): ?(\S*)", practice)
        assert used == [CHECKOUT, "./.github/actions/release-rehearsal"], \
            f"the {registry} rehearsal has steps besides the checkout and the rehearsal action: {used}"
        assert not OWN_RECIPE.search(practice), f"the {registry} rehearsal carries its own toolchain pin or build command"
        assert f"      - release-build-{registry}\n" in gate.group(1), f"the CI gate does not wait for the {registry} rehearsal"
    assert len(runners) == 1, f"release build jobs use different runners: {runners}"
    extra = sorted(name for name in ci_jobs if name.startswith("release-build-") and name[len("release-build-"):] not in BUILT)
    assert not extra, f"CI rehearses packages the release does not build: {extra}"
    assert ("    - uses: ./.github/actions/release-build\n      with:\n        package: ${{ inputs.package }}\n"
            "        version: ${{ steps.version.outputs.version }}\n") in rehearsal, "the rehearsal action does not run the shared build action"
    assert 'run: python3 tools/release-artifact.py create --directory "$RUNNER_TEMP/release"' in rehearsal, \
        "the rehearsal action skips the manifest step"
    assert not re.search(r"(?m)^      (?:if|continue-on-error):", rehearsal), "the rehearsal action has a step that can skip or fail open"
    # The build action ends by checking the files publishing opens, for every package, with no way out.
    build_steps = re.split(r"(?m)^    - ", action)[1:]
    assert build_steps and FILE_CHECK in build_steps[-1], "the build action does not end with the package file check"
    assert not re.search(r"(?m)^      (?:if|continue-on-error):", build_steps[-1]) and "||" not in build_steps[-1], \
        "the package file check can skip or fail open"
    # The pinned Dart SDK is installed where a package is built, published and verified, each time
    # directly before the step that needs it.
    dart = [i for i, step in enumerate(build_steps)
            if step.startswith("if: inputs.package == 'pubdev'\n      uses: ./.github/actions/install-dart\n")]
    assert len(dart) == 1 and build_steps[dart[0] + 1].startswith("name: Build Dart package archive\n"), \
        "the build action does not install the pinned Dart SDK directly before the Dart build"
    for name, needs_dart in (("pubdev", "tools/release/registry.py pubdev "), ("verify", "tools/release/verify-registries.sh")):
        steps = re.split(r"(?m)^      - (?=(?:name|uses|run|id):)", release_jobs[name])[1:]
        installs = [i for i, step in enumerate(steps) if step.startswith("uses: ./.github/actions/install-dart\n")]
        users = [i for i, step in enumerate(steps) if needs_dart in step]
        assert len(installs) == 1 and users and installs[0] < users[0], \
            f"the {name} job does not install the pinned Dart SDK before it uses Dart"
        assert not re.search(r"(?m)^        (?:if|continue-on-error):", steps[installs[0]]), \
            f"the {name} job's Dart install can skip or fail open"
    # One Python builds and publishes the distributions, and one Dart pin serves every job.
    pins = [re.findall(r"python-version: '([^']+)'", text) for text in (action, release_jobs["pypi"])]
    assert len(pins[0]) == 1 and pins[0] == pins[1], f"PyPI build and publish use different Python versions: {pins}"
    assert "dartsdk-" not in release and "dartsdk-" not in ci, "a Dart pin lives outside .github/actions/install-dart"

check_rehearsal(text, ci_text, action_text, rehearsal_text)
for name, original, broken in (
    ("release", "          package: pypi\n", "          package: npm\n"),
    ("release", "      - uses: ./.github/actions/release-build\n        with:\n          package: hex\n",
     "      - uses: erlef/setup-beam@54075bcc5e249e4758d363f27d099f55d843f124\n"
     "      - uses: ./.github/actions/release-build\n        with:\n          package: hex\n"),
    ("release", "      - uses: ./.github/actions/release-build\n        with:\n          package: pubdev\n",
     "      - run: cd sdk/flutter && dart pub publish --dry-run\n"
     "      - uses: ./.github/actions/release-build\n        with:\n          package: pubdev\n"),
    ("release", "          python-version: '3.14.11'\n", "          python-version: '3.14.0'\n"),
    ("release", "      - uses: ./.github/actions/install-dart\n",
     "      - run: curl https://storage.googleapis.com/dart-archive/dartsdk-linux-x64-release.zip\n"),
    ("ci", "  release-build-pubdev:\n", "  release-practice-pubdev:\n"),
    ("ci", "  release-build-crates:\n", "  release-build-maven:\n"),
    ("ci", "    name: Release build rehearsal (Hex)\n    runs-on: ubuntu-latest\n",
     "    name: Release build rehearsal (Hex)\n    runs-on: ubuntu-24.04\n"),
    ("ci", "      - uses: ./.github/actions/release-rehearsal\n        with:\n          package: rubygems\n",
     "      - uses: ./.github/actions/release-rehearsal\n        with:\n          package: npm\n"),
    ("ci", "      - uses: ./.github/actions/release-rehearsal\n        with:\n          package: pypi\n",
     "      - uses: ./.github/actions/release-rehearsal\n        continue-on-error: true\n        with:\n          package: pypi\n"),
    ("ci", "      - uses: ./.github/actions/release-rehearsal\n        with:\n          package: npm\n",
     "      - uses: ./.github/actions/release-rehearsal\n        if: github.event_name == 'push'\n        with:\n          package: npm\n"),
    ("ci", "    if: needs.changes.outputs.full == 'true' || needs.changes.outputs.sdk_flutter == 'true'\n    permissions:\n      contents: read\n    steps:\n      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1\n        with:\n          persist-credentials: false\n      - uses: ./.github/actions/release-rehearsal",
     "    if: needs.changes.outputs.sdk_flutter == 'true'\n    permissions:\n      contents: read\n    steps:\n      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1\n        with:\n          persist-credentials: false\n      - uses: ./.github/actions/release-rehearsal"),
    ("ci", "      - release-build-hex\n", ""),
    # The same two ways out, placed after the step's `with:` block so the step text itself is intact
    # and only the skip and fail-open assertion can refuse them.
    ("ci", "          package: pypi\n", "          package: pypi\n        continue-on-error: true\n"),
    ("ci", "          package: rubygems\n", "          package: rubygems\n        if: github.event_name == 'push'\n"),
    # A rehearsal behind another package's filter, or behind no filter of its own.
    ("ci", "    if: needs.changes.outputs.full == 'true' || needs.changes.outputs.sdk_python == 'true'\n",
     "    if: needs.changes.outputs.full == 'true' || needs.changes.outputs.sdk_ruby == 'true'\n"),
    ("ci", "    if: needs.changes.outputs.full == 'true' || needs.changes.outputs.crates_package == 'true'\n",
     "    if: needs.changes.outputs.full == 'true'\n"),
    # A toolchain step of the rehearsal job's own.
    ("ci", "      - uses: ./.github/actions/release-rehearsal\n        with:\n          package: npm\n",
     "      - uses: actions/setup-node@820762786026740c76f36085b0efc47a31fe5020 # v7.0.0\n"
     "      - uses: ./.github/actions/release-rehearsal\n        with:\n          package: npm\n"),
    ("ci", "      - uses: ./.github/actions/release-rehearsal\n        with:\n          package: hex\n",
     "      - run: echo extra\n      - uses: ./.github/actions/release-rehearsal\n        with:\n          package: hex\n"),
    # The pinned Dart SDK missing where a package is built or published.
    ("action", "    - if: inputs.package == 'pubdev'\n      uses: ./.github/actions/install-dart\n", ""),
    ("release", "      - uses: ./.github/actions/install-dart\n      - name: Publish Dart package if absent\n",
     "      - name: Publish Dart package if absent\n"),
    ("release", "      - uses: ./.github/actions/install-dart\n      - name: Publish Dart package if absent\n",
     "      - uses: ./.github/actions/install-dart\n        if: false\n      - name: Publish Dart package if absent\n"),
    ("release", "      - uses: ./.github/actions/install-dart\n      - name: Install pinned Rust toolchain\n",
     "      - name: Install pinned Rust toolchain\n"),
    # The package file check removed, skipped, ignored or pointed at nothing.
    ("action", "    - name: Check the package files publishing will open\n", "    - name: Check the package files publishing will open\n      if: inputs.package == 'npm'\n"),
    ("action", "    - name: Check the package files publishing will open\n", "    - name: Check the package files publishing will open\n      continue-on-error: true\n"),
    ("action", '--directory "$RUNNER_TEMP/release" --check-files', '--directory "$RUNNER_TEMP/release" --check-files || true'),
    ("action", '--directory "$RUNNER_TEMP/release" --check-files', '--directory "$RUNNER_TEMP/release" --dry-run'),
    ("action", "      if: inputs.package == 'rubygems'\n", "      if: inputs.package == 'gems'\n"),
    ("action", "        python-version: '3.14.11'\n", "        python-version: '3.14.12'\n"),
    ("rehearsal", "    - uses: ./.github/actions/release-build\n", "    - uses: ./.github/actions/other-build\n"),
    ("rehearsal", "    - name: Record the release manifest as the tag run does\n      shell: bash\n",
     "    - name: Record the release manifest as the tag run does\n      continue-on-error: true\n      shell: bash\n"),
    ("rehearsal", "      run: python3 tools/release-artifact.py create", "      run: true # python3 tools/release-artifact.py create"),
):
    texts = {"release": text, "ci": ci_text, "action": action_text, "rehearsal": rehearsal_text}
    changed = texts[name].replace(original, broken)
    assert changed != texts[name], f"mutation did not apply: {original!r}"
    texts[name] = changed
    try:
        check_rehearsal(texts["release"], texts["ci"], texts["action"], texts["rehearsal"])
    except AssertionError:
        pass
    else:
        raise AssertionError(f"rehearsal check failed to reject {original!r} -> {broken!r}")
print("registry workflow authority tests passed")
PY
