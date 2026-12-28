#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.13"
# dependencies = []
# ///
# How to run:
#   uv run scripts/test_workflow_policy.py

import errno
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from dataclasses import replace
from pathlib import Path
from typing import Final
from unittest.mock import patch

import gen_matrix

ROOT: Final = Path(__file__).resolve().parents[1]
RUNS_ON_PREFIX: Final = "runs-on=${{ github.run_id }}-${{ github.run_attempt }}-"
IDENTITY_ASSIGNMENT: Final = (
    "identity=https://github.com/tektum/verity-images/.github/workflows/"
    "publish.yaml@refs/heads/main"
)
MONITOR_IDENTITY_REGEXP: Final = (
    "identity_regexp=^https://github\\.com/tektum/verity-images/\\.github/workflows/"
    "(build|publish)\\.yaml@refs/heads/main$"
)
ISSUER_ASSIGNMENT: Final = "issuer=https://token.actions.githubusercontent.com"
SIGNATURE_COMMAND: Final = (
    "cosign",
    "verify",
    "--certificate-identity",
    "$identity",
    "--certificate-oidc-issuer",
    "$issuer",
    "--certificate-github-workflow-sha",
    "$GITHUB_SHA",
    "${TARGET}@${DIGEST}",
    ">/dev/null",
)
ATTESTATION_COMMAND: Final = (
    "cosign",
    "verify-attestation",
    "--type",
    "spdxjson",
    "--certificate-identity",
    "$identity",
    "--certificate-oidc-issuer",
    "$issuer",
    "--certificate-github-workflow-sha",
    "$GITHUB_SHA",
    "${TARGET}@${DIGEST}",
    ">/dev/null",
)
VERIFY_STEP_COMMANDS: Final = (
    ("set", "-euo", "pipefail"),
    (IDENTITY_ASSIGNMENT,),
    (ISSUER_ASSIGNMENT,),
    SIGNATURE_COMMAND,
    ATTESTATION_COMMAND,
)
CATALOG_JQ_FILTER: Final = (
    ".schemaVersion == 2 and (.images | length > 0) and "
    "all(.images[]; .scan.fixable == 0)"
)
CATALOG_JQ_COMMAND: Final = (
    "devbox",
    "run",
    "--",
    "jq",
    "-e",
    CATALOG_JQ_FILTER,
    "catalog.json",
    ">/dev/null",
)
FULL_INVENTORY_JQ_FILTER: Final = (
    "(.[0].images | map([.name, .version]) | sort) == "
    "(.[1].include | map([.name, .tag_version]) | sort)"
)
BOOTSTRAP_INVENTORY_COMMAND: Final = (
    "devbox", "run", "--", "jq", "-e", "--slurp", FULL_INVENTORY_JQ_FILTER,
    "catalog.json", "expected-images.json", ">/dev/null",
)
CATALOG_INVENTORY_COMMAND: Final = (
    "devbox", "run", "--", "jq", "-e", "--slurp", "--from-file", "scripts/catalog_inventory.jq",
    "catalog.json", "expected-images.json", ">/dev/null",
)


def between(text: str, start: str, end: str) -> str:
    assert text.count(start) == 1
    assert text.count(end) == 1
    return text.split(start, maxsplit=1)[1].split(end, maxsplit=1)[0]


def runner(job: str) -> str:
    line = next(line.strip() for line in job.splitlines() if line.startswith("    runs-on: "))
    return line.removeprefix("runs-on: ").split("  #", maxsplit=1)[0]


def shell_commands(script: str) -> tuple[tuple[str, ...], ...]:
    commands: list[str] = []
    command = ""
    for raw_line in script.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        command = f"{command} {line.removesuffix('\\')}".strip()
        if not line.endswith("\\"):
            commands.append(command)
            command = ""
    assert not command
    return tuple(
        tuple(shlex.split(command, comments=True, posix=True)) for command in commands
    )

def reconciliation_plan(
    runs: list[dict[str, object]],
    ledger: dict[str, int],
    forced: dict[str, object] | None = None,
) -> dict[str, object]:
    result = subprocess.run(
        [
            "jq",
            "--argjson",
            "ledger",
            json.dumps(ledger),
            "--argjson",
            "forced",
            json.dumps(forced),
            "--from-file",
            str(ROOT / "scripts/catalog_reconciliation.jq"),
        ],
        check=True,
        capture_output=True,
        input=json.dumps(runs),
        text=True,
    )
    plan: dict[str, object] = json.loads(result.stdout)
    return plan


def env_pins(workflow: str) -> dict[str, str]:
    return dict(
        line.strip().split(": ", maxsplit=1)
        for line in between(workflow, "\nenv:\n", "\njobs:\n").splitlines()
        if line.startswith("  ") and ": " in line
    )


def check_lock_refresh_policy(build: str) -> None:
    refresh = (ROOT / ".github/workflows/apko-lock-refresh.yaml").read_text(encoding="utf-8")
    triggers = between(refresh, "\non:\n", "\npermissions: {}\n")
    # The monitor passes one validated lock-input batch and scheduled maintenance
    # refreshes every pure APKO input through the same serialized controller.
    assert "  schedule:\n" in triggers
    assert "  workflow_dispatch:\n" in triggers
    assert "      targets:\n" in triggers
    assert "        required: false\n" in triggers
    assert "pull_request" not in refresh and "workflow_run" not in refresh
    assert "\n  push:\n" not in refresh

    assert between(refresh, "permissions: {}\n", "\nenv:\n").endswith(
        "\nconcurrency:\n  group: apko-lock-refresh\n  cancel-in-progress: false\n"
    )
    job = refresh.split("\n  refresh:\n", maxsplit=1)[1]
    assert runner(job) == f"{RUNS_ON_PREFIX}refresh/runner=2cpu-linux-x64"
    assert "\n    timeout-minutes: 60\n" in job
    assert "\n    permissions:\n      actions: write\n      contents: write\n      issues: write\n      pull-requests: write\n    steps:\n" in job
    assert (
        "    if: github.repository == 'tektum/verity-images' && github.ref == 'refs/heads/main'\n"
    ) in job
    assert "persist-credentials: false\n" in job
    pins = env_pins(refresh)
    assert set(pins) == {
        "APKO_VERSION", "APKO_SHA256", "MELANGE_VERSION", "MELANGE_SHA256",
        "GRYPE_VERSION", "GRYPE_SHA256", "SYFT_VERSION", "SYFT_SHA256",
    }
    assert all(env_pins(build)[name] == value for name, value in pins.items())
    assert "scripts/install_image_tools.sh wolfi\n" in job
    assert "          TARGETS: ${{ inputs.targets }}\n" in job
    assert 'python3 scripts/gen_apko_lock_targets.py --targets "$TARGETS"' in job
    assert "python3 scripts/gen_apko_lock_targets.py --all" in job
    assert "scripts/refresh_apko_locks.sh apko-lock-targets.json\n" in job
    proposal_step = job.split("\n      - name: Propose one lock refresh per changed image\n", maxsplit=1)[1]
    assert "          AUTOMERGE_WORKFLOW: apko-lock-automerge.yaml\n" in proposal_step
    assert "          GH_TOKEN: ${{ github.token }}\n" in proposal_step
    assert "          CLOSE_RECOVERED_ISSUES: ${{ inputs.targets == '' }}\n" in proposal_step
    assert "actions/create-github-app-token" not in job
    assert "APKO_LOCK_REFRESH_TOKEN" not in refresh
    assert ".github/workflows/apko-lock-refresh.yaml" not in gen_matrix.GLOBAL_PATHS
    assert "scripts/refresh_apko_locks.sh" not in gen_matrix.GLOBAL_PATHS
    assert "scripts/gen_apko_lock_targets.py" not in gen_matrix.GLOBAL_PATHS

    revisions = (ROOT / ".github/workflows/local-package-revision.yaml").read_text(encoding="utf-8")
    assert "concurrency:" not in revisions
    assert "timeout-minutes: 60" in revisions
    assert "actions: read" in revisions
    assert "Wait for older proposal batches" in revisions
    assert "scripts/serialize_workflow_dispatches.py" in revisions
    assert "RUN_ATTEMPT: ${{ github.run_attempt }}" in revisions
    assert "Propose image-local package revisions" in revisions
    assert "permission-pull-requests: write" in revisions
    assert "scripts/propose_local_package_revisions.py" in revisions
    assert "then . else error(\"invalid local package proposal batch\") end" in revisions
    assert "([.[] | [.context, .recipe]] | unique | length)" in revisions
    assert "scripts/serialize_workflow_dispatches.py" not in gen_matrix.GLOBAL_PATHS
    batch_filter = between(revisions, "          jq -ce '\n", "\n          ' <<<\"$PROPOSALS\"")
    proposal = {
        "context": "images/example",
        "recipe": "images/example/melange.yaml",
        "package": "example",
        "version": "1.0.0",
        "fromEpoch": 0,
        "toEpoch": 1,
        "streams": ["example@1"],
    }
    multiple_recipes = [proposal, {**proposal, "recipe": "images/example/fips.melange.yaml"}]
    accepted = subprocess.run(
        ["jq", "-ce", batch_filter], input=json.dumps(multiple_recipes), text=True, capture_output=True
    )
    assert accepted.returncode == 0
    duplicate = subprocess.run(
        ["jq", "-ce", batch_filter], input=json.dumps([proposal, proposal]), text=True, capture_output=True
    )
    assert duplicate.returncode != 0


def check_slsa_l3_publish(
    build: str, caller_job: str, publish_workflow: str, publish_job: str, action: str
) -> None:
    # SLSA Build L3 needs the build and its provenance in a reusable workflow, so
    # the signer identity is that workflow and not the caller's steps. A
    # regression to an in-job provenance step must fail here.
    permissions = (
        "    permissions:\n"
        "      attestations: write\n"
        "      contents: read\n"
        "      id-token: write\n"
        "      packages: write\n"
    )
    assert ".github/workflows/publish.yaml" in gen_matrix.GLOBAL_PATHS
    # Top-level env does not cross into a reusable workflow, so publish.yaml
    # repeats the tool pins; validate and publish must scan with the same tools.
    assert env_pins(publish_workflow) == env_pins(build)
    triggers = between(publish_workflow, "\non:\n", "\npermissions: {}\n")
    assert triggers == (
        "  workflow_call:\n"
        "    inputs:\n"
        "      images:\n"
        "        description: Image matrix generated by build.yaml.\n"
        "        required: true\n"
        "        type: string\n"
    )
    assert "secrets:" not in publish_workflow and "secrets: inherit" not in build
    assert permissions in publish_job and permissions in caller_job
    assert "\n    steps:\n" not in caller_job
    assert "    uses: ./.github/workflows/publish.yaml\n" in caller_job
    assert "      images: ${{ needs.matrix.outputs.images }}\n" in caller_job
    assert "    if: github.ref == 'refs/heads/main'\n" in publish_job
    assert "    environment: release\n" in publish_job
    assert publish_job.count("uses: ./.github/actions/publish-image\n") == 1
    assert '          publish: "true"\n' in publish_job
    assert 'publish: "true"' not in build
    assert "attest-build-provenance" not in build + publish_workflow
    assert action.count("uses: actions/attest-build-provenance@") == 1
    provenance_step = action.split("    - name: Attach build provenance\n", maxsplit=1)[1].split(
        "\n    - name: Promote release tags\n", maxsplit=1
    )[0]
    assert "      if: inputs.publish == 'true'\n" in provenance_step
    assert "        subject-digest: ${{ steps.push.outputs.digest }}\n" in provenance_step
    # Only build.yaml may call the reusable publisher, so the signer chain stays reviewable.
    callers = [
        path.name
        for path in sorted((ROOT / ".github/workflows").glob("*.y*ml"))
        if "workflows/publish.yaml" in path.read_text(encoding="utf-8")
        and path.name != "publish.yaml"
    ]
    assert callers == ["build.yaml"]
    policy = (ROOT / "docs/POLICY.md").read_text(encoding="utf-8")
    assert (
        "--signer-workflow tektum/verity-images/.github/workflows/publish.yaml" in policy
    )
    check_runner_attestation(publish_job, action, policy)


def check_runner_attestation(publish_job: str, action: str, policy: str) -> None:
    # The runner-environment attestation is what separates "self-hosted" from
    # "fresh, IMDSv2-only instance bound to this job". Removing or unpinning any
    # of its steps, or reordering them, must fail here.
    predicate_type = "https://verity.supply/attestations/runner-environment/v1"
    collect = between(publish_job, "      - name: Collect runner environment\n", "\n      - name: Download native")
    assert 'scripts/runner_environment.sh collect "$RUNNER_TEMP/runner-environment.json"' in collect
    assert "        if:" not in collect and "continue-on-error" not in collect
    materials = between(publish_job, "      - name: Record resolved build materials\n", "\n      - name: Publish image")
    assert 'scripts/runner_environment.sh materials "$RUNNER_TEMP/runner-environment.json"' in materials
    assert "        if:" not in materials and "continue-on-error" not in materials
    assert "          runner-predicate: ${{ runner.temp }}/runner-environment.json\n" in publish_job
    # Collect before any build step can run, materials after the build, both before the publish action.
    order = [
        "      - name: Check out repository\n",
        "      - name: Collect runner environment\n",
        "      - name: Install image tools\n",
        "      - name: Build candidate\n",
        "      - name: Record resolved build materials\n",
        "      - name: Publish image\n",
    ]
    assert [publish_job.index(step) for step in order] == sorted(publish_job.index(step) for step in order)
    # The attestation sits with build provenance, before tags move, so a failed attestation never leaves
    # a promoted tag on a digest that fails the consumer policy.
    assert action.count("uses: actions/attest@") == 1
    attest = between(action, "    - name: Attest runner environment\n", "\n    - name: Promote release tags\n")
    assert (
        action.index("    - name: Attach build provenance\n")
        < action.index("    - name: Attest runner environment\n")
        < action.index("    - name: Promote release tags\n")
    )
    assert re.search(r"      uses: actions/attest@[0-9a-f]{40}  # v\d+\.\d+\.\d+\n", attest)
    assert "      if: inputs.publish == 'true'\n" in attest and "continue-on-error" not in attest
    for line in (
        "        subject-name: ${{ inputs.target-repository }}\n",
        "        subject-digest: ${{ steps.push.outputs.digest }}\n",
        f"        predicate-type: {predicate_type}\n",
        "        predicate-path: ${{ inputs.runner-predicate }}\n",
        "        push-to-registry: true\n",
    ):
        assert line in attest
    assert "scripts/runner_environment.sh" in gen_matrix.GLOBAL_PATHS
    builder = (ROOT / "docs/BUILDER.md").read_text(encoding="utf-8")
    assert f"--predicate-type {predicate_type}" in builder
    assert "--signer-workflow tektum/verity-images/.github/workflows/publish.yaml" in builder
    assert "docs/BUILDER.md" in (ROOT / "README.md").read_text(encoding="utf-8")
    assert "BUILDER.md" in policy


def check_download_retries() -> None:
    # GitHub release and Pages endpoints return transient 5xx responses. Every curl
    # download must retry a bounded number of times and still fail closed; checksum
    # verification stays after the download and is never skipped by a retry.
    paths = sorted(
        [
            *ROOT.glob(".github/actions/*/action.yaml"),
            *ROOT.glob(".github/workflows/*.yaml"),
            *ROOT.glob("scripts/*.sh"),
        ]
    )
    for path in paths:
        # The EC2 metadata service is link-local and probed once by design.
        if path.name == "runner_environment.sh" or path.name.startswith("test_"):
            continue
        text = re.sub(r"\\\n\s*", " ", path.read_text(encoding="utf-8"))
        for line in text.splitlines():
            if not re.search(r"(^|[\s$(])curl\s", line):
                continue
            name = f"{path.relative_to(ROOT)}: {line.strip()}"
            assert re.search(r"--retry 5(\s|$)", line) and "--retry-delay 5" in line, name
            assert not re.search(r"\s(-k|--insecure)\b", line), name
            if "--write-out" not in line:
                # scripts/devbox.sh runs on developer hosts whose curl may predate
                # --retry-all-errors (7.71); plain --retry already covers 5xx.
                if path.name != "devbox.sh":
                    assert "--retry-all-errors" in line, name
                assert re.search(r"\s(--fail|-\w*f\w*)\s", line), name
    apk_repository = (ROOT / ".github/workflows/apk-repository.yaml").read_text(encoding="utf-8")
    base_download = between(
        apk_repository,
        "          for attempt in 1 2 3 4 5; do\n",
        "          base_archive=base-download/verity-apk-repository.tar.zst\n",
    )
    assert "gh release download" in base_download
    assert '[[ "$attempt" -lt 5 ]] || exit 1' in base_download
    assert "sha256sum" not in base_download


def check_matrix_file_handoff(workflow: str) -> None:
    # A full matrix is hundreds of KiB, far past the 128 KiB a single env var or argv string
    # may carry through execve, so a step that receives it that way never starts (E2BIG).
    # Expressions (`fromJSON`), job outputs, and reusable-workflow inputs are not process
    # strings, so they are the only places the matrix JSON may appear.
    allowed = re.compile(
        r"^\s+(images|native): \$\{\{ (steps|needs)\.[a-z-]+\.outputs\.images \}\}$|fromJSON\("
    )
    for path in sorted([*ROOT.glob(".github/workflows/*.yaml"), *ROOT.glob(".github/actions/*/action.yaml")]):
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
            if re.search(r"\b(outputs\.(images|native)|inputs\.images)\b", line):
                assert allowed.search(line), f"{path.relative_to(ROOT)}:{number}: matrix JSON leaves a file: {line}"

    generate_step = between(
        workflow, "      - name: Generate matrix\n", "\n\n      - name: Select source-built images\n"
    )
    select_step = between(workflow, "      - name: Select source-built images\n", "\n\n  native-arm64:\n")
    assert "\n        env:\n" not in select_step
    generate_script = generate_step.split("        run: |\n", maxsplit=1)[1]
    select_script = select_step.split("        run: |\n", maxsplit=1)[1]

    entry = {
        "build_name": "image",
        "category": "tools",
        "context": "images/image/1.0",
        "description": "A synthetic image whose description is as long as the real catalog's ones are.",
        "evidence_file": "dist/image/apko.lock.json",
        "flavor": "plain",
        "input_digest": "sha256:" + "0" * 64,
        "latest": True,
        "major": "1",
        "owner": "tektum",
        "platforms": "linux/amd64,linux/arm64",
        "track": "wolfi",
        "upstream": "https://example.com/upstream/image",
        "version": "1.0",
        "tag_version": "1.0",
    }
    images = 600
    matrix = {
        "include": [dict(entry, name=f"image-{index}", source_built=index % 2 == 0) for index in range(images)]
    }
    payload = json.dumps(matrix, separators=(",", ":"), sort_keys=True)
    assert len(payload) > 2 * 128 * 1024
    if sys.platform == "linux":
        # Proves the fixture reproduces the production failure when passed through env.
        try:
            subprocess.run(["true"], env={**os.environ, "IMAGES": payload}, check=False)
        except OSError as error:
            assert error.errno == errno.E2BIG
        else:
            raise AssertionError("synthetic matrix is too small to exceed the execve string limit")

    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        (work / "bin").mkdir()
        (work / "scripts").mkdir()
        (work / "fixture.json").write_text(payload + "\n", encoding="utf-8")
        python = work / "bin/python3"
        python.write_text('#!/bin/bash\nprintf \'%s\\n\' "$*" > "$ARGS_LOG"\ncat "$FIXTURE"\n', encoding="utf-8")
        python.chmod(0o755)
        trusted_base = work / "scripts/trusted_build_base.sh"
        trusted_base.write_text("#!/bin/bash\nprintf 'trusted-base\\n'\n", encoding="utf-8")
        trusted_base.chmod(0o755)
        for event, ref, base, image, catalog_present, expected in (
            # A recovery dispatch prunes published-current images exactly like a main push.
            (
                "workflow_dispatch",
                "refs/heads/main",
                "recovery-base",
                "",
                True,
                "scripts/gen_matrix.py --changed recovery-base --published catalog.json",
            ),
            ("workflow_dispatch", "refs/heads/main", "recovery-base", "", False, "scripts/gen_matrix.py --changed recovery-base"),
            (
                "workflow_dispatch",
                "refs/heads/main",
                "",
                "",
                True,
                "scripts/gen_matrix.py --all --catalog catalog.json --max-age-hours 24",
            ),
            ("workflow_dispatch", "refs/heads/main", "", "", False, "scripts/gen_matrix.py --all"),
            (
                "workflow_dispatch",
                "refs/heads/main",
                "",
                "image-1@1.0",
                True,
                "scripts/gen_matrix.py --remediate image-1@1.0 --catalog catalog.json --max-age-hours 24",
            ),
            (
                "push",
                "refs/heads/main",
                "event-before",
                "",
                True,
                "scripts/gen_matrix.py --changed trusted-base --published catalog.json",
            ),
            ("pull_request", "refs/pull/1/merge", "pr-base", "", False, "scripts/gen_matrix.py --changed pr-base"),
        ):
            runner_temp = work / "runner-temp"
            runner_temp.mkdir()
            output = work / "github-output"
            output.write_text("", encoding="utf-8")
            catalog_file = work / "catalog.json"
            if catalog_present:
                catalog_file.write_text('{"images":[]}\n', encoding="utf-8")
            environment = {
                "PATH": f"{work / 'bin'}:{os.environ['PATH']}",
                "ARGS_LOG": str(work / "args"),
                "FIXTURE": str(work / "fixture.json"),
                "GITHUB_OUTPUT": str(output),
                "GITHUB_SHA": "head",
                "RUNNER_TEMP": str(runner_temp),
            }
            subprocess.run(
                ["bash", "--noprofile", "--norc", "-e", "-o", "pipefail", "-c", generate_script],
                check=True,
                cwd=work,
                env={**environment, "BASE_SHA": base, "EVENT": event, "IMAGE": image, "REF": ref},
            )
            assert (work / "args").read_text(encoding="utf-8") == expected + "\n", (event, base, image)
            subprocess.run(
                ["bash", "--noprofile", "--norc", "-e", "-o", "pipefail", "-c", select_script],
                check=True,
                cwd=work,
                env=environment,
            )
            # Generate writes images and count; Select then appends the native subset.
            outputs = [line.split("=", maxsplit=1) for line in output.read_text(encoding="utf-8").splitlines()]
            assert [key for key, _ in outputs] == ["images", "count", "images"]
            assert json.loads(outputs[0][1]) == matrix
            assert outputs[1][1] == str(images)
            native = json.loads(outputs[2][1])
            assert native == {"include": [item for item in matrix["include"] if item["source_built"]]}
            shutil.rmtree(runner_temp)
            catalog_file.unlink(missing_ok=True)

    # build-gate reads only the count; a missing count must fail closed, never pass as empty.
    build_gate_script = workflow.split("\n  build-gate:\n", maxsplit=1)[1].split(
        "\n\n      - name:", maxsplit=1
    )[0].split("        run: |\n", maxsplit=1)[1]
    for count, expected in (("", 1), ("x", 1), ("0", 0)):
        result = subprocess.run(
            ["bash", "-c", build_gate_script],
            check=False,
            capture_output=True,
            env={
                **os.environ,
                "EVENT": "push",
                "GITHUB_REF": "refs/heads/main",
                "IMAGE_COUNT": count,
                "MATRIX_RESULT": "success",
                "VALIDATE_RESULT": "skipped",
                "PUBLISH_RESULT": "failure",
                "NATIVE_RESULT": "success",
            },
        )
        assert result.returncode == expected, count


def check_agent_review_revision() -> None:
    agent = (ROOT / ".github/workflows/agent.yaml").read_text(encoding="utf-8")
    assert "  pull_request_review:\n    types: [submitted]\n" in agent
    # A review event runs on the pull request's merge ref, so only the route job may start on it:
    # the gate, and with it the model and the publish token, runs on main alone.
    gate = between(agent, "\n  gate:\n", "\n  agent:\n")
    assert "github.ref == 'refs/heads/main'" in gate
    assert "if: inputs.pr != '' && !inputs.review\n" in gate
    assert "if: inputs.pr != '' && inputs.review\n" in gate
    assert "run: scripts/route_agent_pr_review.sh\n" in gate
    # A review revision's commit is not a build attempt, for the gate as for the route script.
    not_review = '((.commit.message // "") | split("\\n") | any(. == "Agent-Review: true") | not)'
    assert not_review in gate
    assert not_review in (ROOT / "scripts/route_agent_pr_failure.sh").read_text(encoding="utf-8")
    # Review events must not share one concurrency group, or one would cancel another.
    assert "format('wr-{0}', github.event.workflow_run.id || github.run_id)" in agent
    model = between(agent, "\n  agent:\n", "\n  publish:\n")
    # A review revision whose threads were answered meanwhile starts no model, not an issue run.
    assert "    if: needs.gate.outputs.threads != '' || !inputs.review\n" in model
    assert (
        "    permissions:\n      actions: read\n      contents: read\n"
        "      issues: read\n      pull-requests: read\n    steps:"
    ) in model
    assert "secrets." not in model.split("- name: Run agent", maxsplit=1)[1]
    publish = between(agent, "\n  publish:\n", "\n  report-failure:\n")
    assert "REVIEW_THREADS: ${{ needs.gate.outputs.threads }}\n" in publish
    escalate_retry = between(agent, "\n  escalate-retry:\n", "\n  route:\n")
    assert "inputs.pr != '' && !inputs.review &&" in escalate_retry
    route = between(agent, "\n  route:\n", "\n  escalate:\n")
    assert "secrets." not in route
    assert "        with:\n          ref: main\n          persist-credentials: false\n" in route
    # The publish job's own replies come from the app: only Shuni, Baz and people may start a revision.
    assert (
        "(github.event.sender.type != 'Bot' ||\n"
        "          contains(fromJSON('[\"shuni-bot[bot]\", \"baz-reviewer[bot]\"]'), github.event.sender.login))"
    ) in route
    assert "REVIEWER: ${{ github.event.review.user.login }}\n" in route
    assert "-f issue=\"$ROUTE_ISSUE\" -f pr=\"$ROUTE_PR\" -f review=true\n" in route
    escalate = agent.split("\n  escalate:\n", maxsplit=1)[1]
    assert "REASON: ${{ needs.route.outputs.reason }}\n" in escalate


def main() -> None:
    action = (ROOT / ".github/actions/publish-image/action.yaml").read_text(
        encoding="utf-8"
    )
    assert action.count(
        "          ${{ inputs.build-directory }}/apko-sbom/*.spdx.json\n"
    ) == 1
    assert action.count(
        'DOCKER_DEFAULT_PLATFORM="linux/$arch" "$TEST" "${CANDIDATE}-${arch}" "$FLAVOR"\n'
    ) == 2
    catalog = (ROOT / ".github/workflows/catalog.yaml").read_text(encoding="utf-8")
    monitor = (ROOT / ".github/workflows/monitor.yaml").read_text(encoding="utf-8")
    security_automerge = (
        ROOT / ".github/workflows/security-floor-automerge.yaml"
    ).read_text(encoding="utf-8")
    apko_lock_automerge = (
        ROOT / ".github/workflows/apko-lock-automerge.yaml"
    ).read_text(encoding="utf-8")
    monitor_script = (ROOT / "scripts/monitor_sboms.sh").read_text(encoding="utf-8")
    monitor_sarif = (ROOT / "scripts/build_monitor_sarif.py").read_text(
        encoding="utf-8"
    )
    dashboard_script = (ROOT / "scripts/build_image_dashboard.py").read_text(
        encoding="utf-8"
    )

    lint = (ROOT / ".github/workflows/lint.yaml").read_text(encoding="utf-8")
    workflow = (ROOT / ".github/workflows/build.yaml").read_text(encoding="utf-8")

    assert ".github/workflows/build.yaml" in gen_matrix.GLOBAL_PATHS
    assert "scripts/gen_matrix.py" not in gen_matrix.GLOBAL_PATHS
    assert not (ROOT / "pipelines/go/bump.yaml").exists()
    assert not [
        path
        for root in ("images", "patched")
        for path in (ROOT / root).glob("**/*melange.yaml")
        if "uses: go/bump" in path.read_text(encoding="utf-8")
    ]
    assert gen_matrix.GO_REMEDIATE_PATHS == {
        "pipelines/go/remediate.yaml",
        "pipelines/go/untagged-release-modules.json",
        "scripts/build_candidate.sh",
    }
    # The scan gate reads the same allowlist as go/remediate.
    assert "pipelines/go/untagged-release-modules.json" in gen_matrix.GLOBAL_PATHS
    assert "scripts/untagged_go_modules.py" in gen_matrix.GLOBAL_PATHS
    assert gen_matrix.COREPACK_INSTALL_PATHS == {
        "pipelines/corepack/install.yaml",
        "scripts/build_candidate.sh",
    }
    assert gen_matrix.CARGO_REMEDIATE_PATHS == {
        "pipelines/cargo/remediate.yaml",
        "scripts/build_candidate.sh",
    }

    image_catalog = [
        (directory, gen_matrix.parse_metadata(directory / "metadata.yaml"))
        for directory in gen_matrix.image_directories()
    ]

    fixed_pipeline_policies = (
        (gen_matrix.GO_REMEDIATE_PATHS, gen_matrix.GO_REMEDIATE_SAMPLE),
        (gen_matrix.COREPACK_INSTALL_PATHS, gen_matrix.COREPACK_INSTALL_SAMPLE),
    )
    fixed_shared_samples = {
        configured_sample for _, configured_sample in fixed_pipeline_policies
    }
    enabled_catalog = [
        (directory, metadata)
        for directory, metadata in image_catalog
        if metadata.enabled
    ]
    enabled_metadata = {
        directory.relative_to(ROOT).as_posix(): metadata
        for directory, metadata in enabled_catalog
    }

    def variants_for(context: str) -> set[tuple[str, str]]:
        assert context in enabled_metadata
        return {(context, flavor) for flavor in enabled_metadata[context].flavors}

    def global_shared_variants() -> set[tuple[str, str]]:
        samples = {
            (metadata.track, flavor): gen_matrix.GLOBAL_SAMPLES.get(
                (metadata.track, flavor)
            )
            or min(
                candidate.relative_to(ROOT).as_posix()
                for candidate, candidate_metadata in enabled_catalog
                if candidate_metadata.track == metadata.track
                and flavor in candidate_metadata.flavors
            )
            for _, metadata in enabled_catalog
            for flavor in metadata.flavors
        }
        return {
            (context, flavor) for (_, flavor), context in samples.items()
        }

    def shared_policy_contributions(
        changed_path: str,
    ) -> list[set[tuple[str, str]]]:
        contributions: list[set[tuple[str, str]]] = []
        if changed_path in gen_matrix.GLOBAL_PATHS:
            contributions.append(global_shared_variants())
        if changed_path in gen_matrix.APK_REPOSITORY_PATHS:
            contributions.append(
                {
                    (directory.relative_to(ROOT).as_posix(), flavor)
                    for directory, metadata in enabled_catalog
                    if metadata.track == "wolfi"
                    for flavor in metadata.flavors
                    if gen_matrix.uses_apk_repository(directory, flavor)
                }
            )
        for paths, configured_sample in fixed_pipeline_policies:
            if changed_path in paths:
                contributions.append(variants_for(configured_sample))
        if changed_path in gen_matrix.CARGO_REMEDIATE_PATHS:
            cargo_sample = min(
                (
                    directory.relative_to(ROOT).as_posix()
                    for directory, _ in enabled_catalog
                    if gen_matrix.uses_cargo_remediate(directory)
                ),
                default="",
            )
            contributions.append(variants_for(cargo_sample) if cargo_sample else set())
        return contributions

    def expected_shared_variants(changed_path: str) -> set[tuple[str, str]]:
        return set().union(*shared_policy_contributions(changed_path))

    def assert_shared_matrix(changed_path: str) -> list[tuple[str, str]]:
        with patch.object(gen_matrix, "changed_paths", return_value={changed_path}):
            entries = gen_matrix.generate("base")["include"]
        actual = [(entry["context"], entry["flavor"]) for entry in entries]
        assert len(actual) == len(set(actual))
        assert set(actual) == expected_shared_variants(changed_path)
        return actual

    shared_paths = set().union(
        gen_matrix.GLOBAL_PATHS,
        gen_matrix.APK_REPOSITORY_PATHS,
        gen_matrix.CARGO_REMEDIATE_PATHS,
        *(paths for paths, _ in fixed_pipeline_policies),
    )
    for changed_path in shared_paths:
        assert_shared_matrix(changed_path)

    consumer_variants = [
        (directory, flavor)
        for directory in gen_matrix.image_directories()
        if gen_matrix.uses_go_remediate(directory)
        for flavor in gen_matrix.parse_metadata(directory / "metadata.yaml").flavors
    ]
    fingerprints = {
        variant: gen_matrix.input_digest(*variant)
        for variant in consumer_variants
    }
    pipeline = ROOT / "pipelines/go/remediate.yaml"
    read_bytes = Path.read_bytes

    def changed_pipeline(path: Path) -> bytes:
        content = read_bytes(path)
        return content + b"\n" if path == pipeline else content

    with patch.object(Path, "read_bytes", changed_pipeline):
        assert all(
            gen_matrix.input_digest(*variant) != fingerprints[variant]
            for variant in consumer_variants
        )

    cargo_pipeline = ROOT / "pipelines/cargo/remediate.yaml"
    assert cargo_pipeline.is_file()

    def changed_cargo_pipeline(path: Path) -> bytes:
        content = read_bytes(path)
        return content + b"\n" if path == cargo_pipeline else content

    multi_flavor_candidates = sorted(
        (
            (directory, metadata)
            for directory, metadata in enabled_catalog
            if len(metadata.flavors) > 1
            and directory.relative_to(ROOT).as_posix() not in fixed_shared_samples
        ),
        key=lambda item: item[0].relative_to(ROOT).as_posix(),
    )
    assert len(multi_flavor_candidates) >= 2
    cargo_catalog = multi_flavor_candidates[:2]
    cargo_consumers = tuple(directory for directory, _ in cargo_catalog)
    cargo_candidate_paths = tuple(
        directory.relative_to(ROOT).as_posix() for directory in cargo_consumers
    )
    unrelated, unrelated_metadata = next(
        (directory, metadata)
        for directory, metadata in enabled_catalog
        if directory not in cargo_consumers
        and directory.relative_to(ROOT).as_posix() not in fixed_shared_samples
    )
    unrelated_path = unrelated.relative_to(ROOT).as_posix()
    assert cargo_candidate_paths[0] < cargo_candidate_paths[1]

    for active_consumers in ((), cargo_consumers[:1], cargo_consumers):
        active_consumer_set = set(active_consumers)
        active_paths = {
            directory.relative_to(ROOT).as_posix() for directory in active_consumers
        }
        expected_cargo = variants_for(min(active_paths)) if active_paths else set()
        with patch.object(
            gen_matrix,
            "uses_cargo_remediate",
            side_effect=lambda directory: directory in active_consumer_set,
        ):
            for changed_path in gen_matrix.CARGO_REMEDIATE_PATHS:
                selected = set(assert_shared_matrix(changed_path))
                cargo_candidate_variants = set().union(
                    *(variants_for(path) for path in cargo_candidate_paths)
                )
                assert selected & cargo_candidate_variants == expected_cargo
                assert not selected & variants_for(unrelated_path)

    cargo_consumer_set = set(cargo_consumers)
    with patch.object(
        gen_matrix,
        "uses_cargo_remediate",
        side_effect=lambda directory: directory in cargo_consumer_set,
    ):
        cargo_only = set(assert_shared_matrix("pipelines/cargo/remediate.yaml"))
        max_sample_mutation = variants_for(max(cargo_candidate_paths))
        assert cargo_only != max_sample_mutation

        go_cargo_path = "pipelines/go/remediate.yaml"
        with patch.object(
            gen_matrix,
            "CARGO_REMEDIATE_PATHS",
            gen_matrix.CARGO_REMEDIATE_PATHS | {go_cargo_path},
        ):
            contributions = shared_policy_contributions(go_cargo_path)
            selected = set(assert_shared_matrix(go_cargo_path))
            assert len(contributions) == 2
            for omitted in range(len(contributions)):
                without_one = set().union(
                    *(contribution for index, contribution in enumerate(contributions) if index != omitted)
                )
                assert selected != without_one

        build_candidate_contributions = shared_policy_contributions(
            "scripts/build_candidate.sh"
        )
        build_candidate_variants = set(
            assert_shared_matrix("scripts/build_candidate.sh")
        )
        assert len(build_candidate_contributions) == 3
        for omitted in range(len(build_candidate_contributions)):
            without_one = set().union(
                *(
                    contribution
                    for index, contribution in enumerate(build_candidate_contributions)
                    if index != omitted
                )
            )
            assert build_candidate_variants != without_one

    go_cargo_path = "pipelines/go/remediate.yaml"
    overlapping_consumer = ROOT / gen_matrix.GO_REMEDIATE_SAMPLE
    with (
        patch.object(
            gen_matrix,
            "CARGO_REMEDIATE_PATHS",
            gen_matrix.CARGO_REMEDIATE_PATHS | {go_cargo_path},
        ),
        patch.object(
            gen_matrix,
            "uses_cargo_remediate",
            side_effect=lambda directory: directory == overlapping_consumer,
        ),
    ):
        overlapping = assert_shared_matrix(go_cargo_path)
    for variant in variants_for(gen_matrix.GO_REMEDIATE_SAMPLE):
        assert overlapping.count(variant) == 1
    cargo_consumer_set = set(cargo_consumers)
    with patch.object(
        gen_matrix,
        "uses_cargo_remediate",
        side_effect=lambda directory: directory in cargo_consumer_set,
    ):
        consumer_variants = [
            (directory, flavor)
            for directory, metadata in cargo_catalog
            for flavor in metadata.flavors
        ]
        consumer_fingerprints = {
            variant: gen_matrix.input_digest(*variant) for variant in consumer_variants
        }
        unrelated_variants = [
            (unrelated, flavor) for flavor in unrelated_metadata.flavors
        ]
        unrelated_fingerprints = {
            variant: gen_matrix.input_digest(*variant) for variant in unrelated_variants
        }
        with patch.object(Path, "read_bytes", changed_cargo_pipeline):
            assert all(
                gen_matrix.input_digest(*variant) != consumer_fingerprints[variant]
                for variant in consumer_variants
            )
            assert all(
                gen_matrix.input_digest(*variant) == unrelated_fingerprints[variant]
                for variant in unrelated_variants
            )
    with patch.object(
        gen_matrix, "changed_paths", return_value={".github/workflows/build.yaml"}
    ):
        samples = gen_matrix.generate("base")["include"]
    sample_paths = {
        (sample["track"], sample["flavor"]): sample["context"]
        for sample in samples
    }
    actual_pairs = {
        (metadata.track, flavor)
        for directory in gen_matrix.image_directories()
        if (metadata := gen_matrix.parse_metadata(directory / "metadata.yaml")).enabled
        for flavor in metadata.flavors
    }
    assert len(samples) == len(sample_paths)
    assert sample_paths.keys() == actual_pairs
    assert gen_matrix.GLOBAL_SAMPLES.items() <= sample_paths.items()
    all_variants = [
        (directory, flavor)
        for directory in gen_matrix.image_directories()
        if (metadata := gen_matrix.parse_metadata(directory / "metadata.yaml")).enabled
        for flavor in metadata.flavors
    ]
    assert len(samples) < len(all_variants)
    parse_metadata = gen_matrix.parse_metadata

    def unknown_flavor_metadata(path: Path) -> gen_matrix.Metadata:
        metadata = parse_metadata(path)
        if path.parent.relative_to(ROOT).as_posix() in {"images/static", "images/go/1.26"}:
            return replace(metadata, flavors=(*metadata.flavors, "unknown"))
        return metadata

    with (
        patch.object(gen_matrix, "parse_metadata", side_effect=unknown_flavor_metadata),
        patch.object(gen_matrix, "changed_paths", return_value={".github/workflows/build.yaml"}),
    ):
        samples = gen_matrix.generate("base")["include"]
    assert [
        (sample["track"], sample["context"])
        for sample in samples
        if sample["flavor"] == "unknown"
    ] == [("wolfi", "images/go/1.26")]
    assert "  merge_group:\n    types: [checks_requested]\n" in lint
    assert (
        "      base-sha:\n"
        "        description: Trusted base commit SHA for changed-image recovery\n"
        "        required: false\n"
        "        type: string\n"
        in workflow
    )
    assert (
        "      image:\n"
        "        description: Exact vulnerable image stream as NAME@VERSION\n"
        "        required: false\n"
        "        type: string\n"
        in workflow
    )

    assert (
        "          BASE_SHA: >-\n"
        "            ${{ inputs['base-sha'] || github.event.pull_request.base.sha ||\n"
        "            github.event.merge_group.base_sha || github.event.before }}\n"
        in workflow
    )
    assert "          IMAGE: ${{ inputs.image }}\n" in workflow
    # A main push never diffs from github.event.before: replaced pending runs would strand
    # their images. It diffs from the last successful main push run instead.
    assert (
        '          if [[ "$EVENT" == push && "$REF" == refs/heads/main ]]; then\n'
        '            # github.event.before is not a delta base: GitHub keeps one pending run per\n'
        in workflow
    )
    assert '            BASE_SHA=$(scripts/trusted_build_base.sh "$GITHUB_SHA")\n' in workflow
    assert (
        "          GH_TOKEN: ${{ github.event_name == 'push' && github.ref == 'refs/heads/main' && github.token || '' }}\n"
        "          IMAGE: ${{ inputs.image }}\n"
        in workflow
    )
    assert '          if [[ "$EVENT" == workflow_dispatch && -n "$IMAGE" ]]; then\n' in workflow
    assert '            [[ -z "$BASE_SHA" ]] || {\n' in workflow
    assert '            args=(--remediate "$IMAGE")\n' in workflow
    assert '            [[ ! -f catalog.json ]] || args+=(--catalog catalog.json --max-age-hours 24)\n' in workflow
    assert '            python3 scripts/gen_matrix.py "${args[@]}" > "$images"\n' in workflow
    # A base-sha recovery dispatch must not fall into the age-bounded full rebuild.
    assert '          elif [[ "$EVENT" == workflow_dispatch && -z "$BASE_SHA" && -f catalog.json ]]; then\n' in workflow
    assert 'scripts/gen_matrix.py --all --catalog catalog.json --max-age-hours 24 > "$images"' in workflow
    assert '          elif [[ "$EVENT" == workflow_dispatch && -z "$BASE_SHA" ]]; then\n' in workflow
    assert '            python3 scripts/gen_matrix.py --all > "$images"\n' in workflow
    assert '            python3 scripts/gen_matrix.py --changed "$BASE_SHA" > "$images"\n' in workflow
    # A version-authority change moves a published identity, so main rebuilds any
    # identity the published catalog does not carry yet.
    assert '          elif [[ "$REF" == refs/heads/main && -f catalog.json ]]; then\n' in workflow
    assert (
        '            python3 scripts/gen_matrix.py --changed "$BASE_SHA" --published catalog.json > "$images"\n'
        in workflow
    )
    assert "        if: github.event_name == 'workflow_dispatch' || github.ref == 'refs/heads/main'\n" in workflow
    assert ") || status=000\n" in workflow

    verify_step = between(
        action,
        "    - name: Verify published signature and SPDX SBOM\n",
        "\n    - name: Attach build provenance\n",
    )
    assert verify_step.startswith("      if: inputs.publish == 'true'\n")
    assert verify_step.count("      run: |\n") == 1
    verify_script = verify_step.split("      run: |\n", maxsplit=1)[1]
    assert action.count("\n        cosign verify") == 2
    assert shell_commands(verify_script) == VERIFY_STEP_COMMANDS

    sign_step = between(
        action,
        "    - name: Sign digest and attach platform SPDX SBOMs\n",
        "\n    - name: Verify published signature and SPDX SBOM\n",
    )
    assert (
        'scripts/attest_sboms.sh "$TARGET" "$DIGEST" "$SBOM_DIRECTORY"\n'
        in sign_step
    )

    # The provenance and runner attestations rewrite the same registry tag, so
    # the records are checked again after them and before any release tag moves.
    recheck_step = between(
        action,
        "    - name: Attest runner environment\n",
        "\n    - name: Promote release tags\n",
    )
    assert (
        'scripts/attest_sboms.sh "$TARGET" "$DIGEST" "$SBOM_DIRECTORY" --check\n'
        in recheck_step
    )

    # github.event.inputs (not the bare inputs context) is required here:
    # inputs is unavailable in a top-level workflow concurrency expression.
    # Every exact-image dispatch gets its own group so GitHub's one-pending-
    # run-per-group limit can never let one dispatched stream silently evict
    # another's queued rebuild; push/pull_request/merge_group/base-sha
    # catch-up runs keep sharing the original single group unchanged.
    workflow_policy = between(workflow, "permissions: {}\n", "\nenv:\n")
    assert workflow_policy == (
        "\nconcurrency:\n"
        "  group: >-\n"
        "    build-images-${{ github.ref }}${{ github.event.inputs.image &&\n"
        "    format('-{0}', github.event.inputs.image) || '' }}\n"
        "  cancel-in-progress: ${{ github.event_name == 'pull_request' }}\n"
    )
    catalog_policy = between(catalog, "permissions: {}\n", "\njobs:\n")
    assert catalog_policy == (
        "\nconcurrency:\n"
        "  group: catalog-pages\n"
        "  cancel-in-progress: false\n"
    )
    security_triggers = security_automerge.split("\npermissions: {}\n", maxsplit=1)[0]
    assert "on:  # zizmor: ignore[dangerous-triggers]\n" in security_triggers
    assert (
        "  workflow_run:\n"
        "    workflows: [Lint]\n"
        "    types: [requested]\n"
        "    branches: ['renovate/**']\n"
    ) in security_triggers
    assert "  workflow_dispatch:\n" in security_triggers
    # GitHub blocks pull_request_target in public repositories without an event policy.
    assert "  pull_request_target:\n" not in security_triggers
    security_policy = between(security_automerge, "permissions: {}\n", "\njobs:\n")
    assert "security-floor-${{ github.event.workflow_run.head_branch || inputs.pr-number }}" in security_policy
    assert "  cancel-in-progress: true\n" in security_policy
    security_job = security_automerge.split("\n  approve:\n", maxsplit=1)[1]
    assert "github.event.workflow_run.actor.login == 'renovate[bot]'" in security_job
    assert "github.event.workflow_run.triggering_actor.login == 'renovate[bot]'" in security_job
    assert "github.event.workflow_run.event == 'pull_request'" in security_job
    assert (
        "github.event.workflow_run.head_repository.full_name == github.repository"
        in security_job
    )
    # The manual path is for the automation owner, named in a repository variable and not in the file.
    assert "github.actor == vars.AUTOMATION_OWNER))" in security_job
    assert "github.event_name == 'workflow_run'" in security_job
    assert "github.event_name == 'workflow_dispatch'" in security_job
    assert runner(security_job) == f"{RUNS_ON_PREFIX}approve/runner=1cpu-linux-x64"
    assert "\n    timeout-minutes: 10\n" in security_job
    assert (
        "\n    permissions:\n"
        "      contents: read\n"
        "      pull-requests: read\n"
        "    steps:\n"
        in security_job
    )
    security_steps = (
        "uses: actions/checkout@",
        "ref: ${{ github.event.repository.default_branch }}",
        "persist-credentials: false",
        "scripts/validate_security_floor_pr.py",
        "uses: actions/create-github-app-token@",
        "gh api --method POST",
        'gh pr merge "$PR_NUMBER" --repo "$REPOSITORY" --auto',
    )
    positions = tuple(security_job.index(step) for step in security_steps)
    assert positions == tuple(sorted(positions))
    assert "github.event.pull_request.head" not in security_job
    assert "          permission-contents: write\n" in security_job
    assert "          permission-pull-requests: write\n" in security_job
    assert "          app-id: ${{ secrets.APP_ID }}\n" in security_job
    assert "          private-key: ${{ secrets.APP_PEM }}\n" in security_job
    assert "          GH_TOKEN: ${{ steps.squawk.outputs.token }}\n" in security_job
    assert '            --field commit_id="$HEAD_SHA" \\\n' in security_job
    assert "--admin" not in security_job
    apko_lock_triggers = apko_lock_automerge.split("\npermissions: {}\n", maxsplit=1)[0]
    assert "  workflow_dispatch:\n" in apko_lock_triggers
    assert "      pr-number:\n" in apko_lock_triggers
    assert "pull_request" not in apko_lock_triggers
    apko_lock_policy = between(apko_lock_automerge, "permissions: {}\n", "\njobs:\n")
    assert "apko-lock-automerge-${{ inputs.pr-number }}" in apko_lock_policy
    assert "  cancel-in-progress: true\n" in apko_lock_policy
    apko_lock_job = apko_lock_automerge.split("\n  approve:\n", maxsplit=1)[1]
    assert "github.actor == 'github-actions[bot]'" in apko_lock_job
    assert runner(apko_lock_job) == f"{RUNS_ON_PREFIX}approve/runner=1cpu-linux-x64"
    assert "\n    timeout-minutes: 10\n" in apko_lock_job
    assert 'startswith("apko-lock/")' in apko_lock_job
    assert '.user.login == "github-actions[bot]"' in apko_lock_job
    assert "      head-sha:\n" in apko_lock_triggers
    assert ".head.sha == $expected" in apko_lock_job
    assert ".changed_files" in apko_lock_job
    assert "previous_filename" in apko_lock_job
    assert "permission-actions: write" in apko_lock_job
    assert "/actions/runs/${run_id}/approve" in apko_lock_job
    assert 'commit_id="$HEAD_SHA"' in apko_lock_job
    assert '--match-head-commit "$HEAD_SHA"' in apko_lock_job
    assert "--admin" not in apko_lock_job
    assert "\n  schedule:\n" not in workflow
    assert (
        "  GRYPE_VERSION: 0.116.1\n"
        "  GRYPE_SHA256: 0122df7b655981abe547ad3d2190d65551dac6a2bfc80b4dc2a989b5d0587458\n"
        in workflow
    )
    monitor_triggers = between(monitor, "\non:\n", "\npermissions: {}\n")
    # Monitoring is scheduled, operator-started, or called by trusted catalog publication.
    assert '  schedule:\n    - cron: "17 3 * * *"\n' in monitor_triggers
    assert "  workflow_call:\n" in monitor_triggers
    assert "  workflow_dispatch:\n" in monitor_triggers
    assert monitor_triggers.count("      shards:\n") == 2
    assert "JSON array of complete monitor shards" in monitor_triggers
    assert "pull_request" not in monitor_triggers
    assert "workflow_run" not in monitor_triggers
    assert "\n  push:\n" not in monitor_triggers
    assert between(monitor, "permissions: {}\n", "\nenv:\n") == (
        "\nconcurrency:\n"
        "  group: monitor-published-images\n"
        "  cancel-in-progress: false\n"
    )
    monitor_pins = env_pins(monitor)
    assert set(monitor_pins) == {
        "GRYPE_VERSION",
        "GRYPE_SHA256",
        "IMAGE_DASHBOARD_ISSUE",
    }
    assert monitor_pins["IMAGE_DASHBOARD_ISSUE"] == '"1091"'
    assert all(
        env_pins(workflow)[name] == monitor_pins[name]
        for name in ("GRYPE_VERSION", "GRYPE_SHA256")
    )

    catalog_job = between(catalog, "\n  catalog:\n", "\n  deploy:\n")
    catalog_monitor_job = catalog.split("\n  monitor:\n", maxsplit=1)[1]
    snapshot_job = between(monitor, "\n  snapshot:\n", "\n  monitor:\n")
    monitor_job = between(monitor, "\n  monitor:\n", "\n  dashboard:\n")
    dashboard_job = monitor.split("\n  dashboard:\n", maxsplit=1)[1]

    assert "    if: github.repository == 'tektum/verity-images'\n" in snapshot_job
    assert runner(snapshot_job) == f"{RUNS_ON_PREFIX}snapshot/runner=1cpu-linux-x64/spot=false"
    assert "\n    timeout-minutes: 10\n" in snapshot_job
    assert "\n    permissions:\n      contents: read\n    steps:\n" in snapshot_job
    snapshot_steps = (
        "uses: actions/checkout@",
        "persist-credentials: false",
        "uses: ./.github/actions/setup-jq",
        "id: scope",
        "shards must be a non-empty JSON array of indices 0 through 7",
        "published-catalog.json",
        "https://tektum.github.io/verity-images/catalog.json",
        "python3 scripts/gen_matrix.py --all > expected-images-all.json",
        "scripts/catalog_inventory.jq",
        "scripts/build_monitor_inventory.py",
        "expected-images-all.json expected-images.json",
        "uses: actions/upload-artifact@",
        "name: monitor-input",
    )
    positions = tuple(snapshot_job.index(step) for step in snapshot_steps)
    assert positions == tuple(sorted(positions))
    assert "([.[0].images[] | [.name, .version]] | sort) ==" in snapshot_job
    assert "([.[1].include[] | [.name, .tag_version]] | sort)" in snapshot_job
    assert "catalog_inventory.jq" in snapshot_job
    assert "build_monitor_inventory.py" in snapshot_job
    assert "expected-images-all.json" in snapshot_job

    assert "    needs: snapshot\n" in monitor_job
    assert "\n    timeout-minutes: 60\n" in monitor_job
    assert (
        "\n    permissions:\n"
        "      contents: read\n"
        "      security-events: write\n"
        "    strategy:\n"
        in monitor_job
    )
    assert "issues: write" not in monitor_job
    assert "id-token: write" not in monitor_job
    assert (
        "    strategy:\n"
        "      fail-fast: false\n"
        "      matrix:\n"
        "        shard: ${{ fromJSON(needs.snapshot.outputs.shards) }}\n"
        in monitor_job
    )
    monitor_steps = (
        "uses: actions/checkout@",
        "persist-credentials: false",
        "uses: actions/download-artifact@",
        "name: monitor-input",
        "uses: ./.github/actions/setup-jq",
        "scripts/install_image_tools.sh monitor",
        "uses: sigstore/cosign-installer@",
        'scripts/monitor_sboms.sh catalog.json expected-images.json "$SHARD" "$SHARDS" monitor',
        "python3 scripts/build_monitor_sarif.py monitor/manifest.json",
        "uses: github/codeql-action/upload-sarif@",
        "name: monitor-${{ matrix.shard }}",
        "name: monitor-evidence-${{ matrix.shard }}",
    )
    positions = tuple(monitor_job.index(step) for step in monitor_steps)
    assert positions == tuple(sorted(positions))
    assert "https://tektum.github.io/verity-images/catalog.json" not in monitor_job
    assert "python3 scripts/gen_matrix.py --all" not in monitor_job
    assert "          cosign-release: v3.0.6\n" in monitor_job
    scan_step = between(
        monitor_job,
        "      - name: Scan published SBOMs\n",
        "\n      - name: Build code scanning results\n",
    )
    assert (
        "          SHARD: ${{ matrix.shard }}\n"
        '          SHARDS: "8"\n'
        "        run: |\n"
        '          export PATH="$RUNNER_TEMP/verity-tools:$PATH"\n'
        '          scripts/monitor_sboms.sh catalog.json expected-images.json "$SHARD" "$SHARDS" monitor\n'
        in scan_step
    )
    assert "${{" not in scan_step.split("        run: |\n", maxsplit=1)[1]
    assert (
        "python3 scripts/build_monitor_sarif.py monitor/manifest.json \\\n"
        "            monitor/results.sarif monitor/report.json\n"
        in monitor_job
    )
    sarif_upload = between(
        monitor_job,
        "      - name: Upload code scanning results\n",
        "\n      - name: Upload dashboard shard report\n",
    )
    assert "uses: github/codeql-action/upload-sarif@" in sarif_upload
    assert "          sarif_file: monitor/results.sarif\n" in sarif_upload
    assert "          category: verity-monitor-${{ matrix.shard }}\n" in sarif_upload

    assert "needs.snapshot.result == 'success'" in dashboard_job
    assert "needs.monitor.result == 'success'" in dashboard_job
    assert "needs.snapshot.outputs.full == 'true'" in dashboard_job
    assert "github.ref == 'refs/heads/main'" in dashboard_job
    assert runner(dashboard_job) == f"{RUNS_ON_PREFIX}dashboard/runner=1cpu-linux-x64/spot=false"
    assert (
        "\n    permissions:\n"
        "      actions: write\n"
        "      contents: read\n"
        "      issues: write\n"
        "      pull-requests: read\n"
        "    steps:\n"
        in dashboard_job
    )
    assert "pattern: monitor-[0-7]" in dashboard_job
    assert "python3 scripts/build_image_dashboard.py dashboard-input" in dashboard_job
    assert (
        "      - name: Append factory metrics\n        continue-on-error: true\n"
        in dashboard_job
    )
    assert (
        "      - name: Download scan evidence\n        id: evidence\n        continue-on-error: true\n"
        in dashboard_job
    )
    assert (
        "      - name: Append unused suppressions\n        if: steps.evidence.outcome == 'success'\n"
        "        continue-on-error: true\n"
        in dashboard_job
    )
    assert ".title == \"Image Dashboard\"" in dashboard_job
    assert ".state == \"open\"" in dashboard_job
    assert "<!-- verity-image-dashboard/v1 -->" in dashboard_job
    assert 'gh issue edit "$DASHBOARD_ISSUE"' in dashboard_job
    assert "gh issue create" not in dashboard_job
    assert dashboard_job.index("scripts/build_image_dashboard.py") < dashboard_job.index(
        'gh issue edit "$DASHBOARD_ISSUE"'
    )

    assert "      monitor-shards: ${{ steps.monitor-scope.outputs.shards }}\n" in catalog_job
    assert "      - scripts/select_monitor_shards.py\n" in catalog
    assert "id: monitor-scope" in catalog_job
    assert "scripts/select_monitor_shards.py" in catalog_job
    assert "needs: [catalog, deploy]" in catalog_monitor_job
    assert "uses: ./.github/workflows/monitor.yaml" in catalog_monitor_job
    assert "shards: ${{ needs.catalog.outputs.monitor-shards }}" in catalog_monitor_job
    assert "security-events: write" in catalog_monitor_job
    # The caller grants the union of the called jobs' permissions, or the run never starts.
    for block in monitor.split("\n    permissions:\n")[1:]:
        for line in block.split("\n    steps:", 1)[0].split("\n    strategy:", 1)[0].splitlines():
            assert f"      {line.strip()}\n" in catalog_monitor_job, line
    # Evidence upload happens before the finding-aware dispatcher, so a failed
    # controller dispatch cannot lose the consolidated monitor evidence.
    assert "scripts/dispatch_vulnerability_rebuilds.sh image-dashboard.json\n" in dashboard_job
    assert dashboard_job.index('gh issue edit "$DASHBOARD_ISSUE"') < dashboard_job.index(
        "Upload dashboard evidence"
    )
    assert dashboard_job.index("Upload dashboard evidence") < dashboard_job.index(
        "scripts/dispatch_vulnerability_rebuilds.sh"
    )

    assert monitor.count("uses: actions/checkout@") == 4
    assert monitor.count("uses: ./.github/actions/setup-jq") == 2
    health_job = monitor.split("\n  health:\n", maxsplit=1)[1]
    assert "needs: [snapshot, monitor, dashboard]" in health_job
    assert "needs.snapshot.result != 'success'" in health_job
    assert "needs.monitor.result != 'success'" in health_job
    assert "needs.dashboard.result != 'success'" in health_job
    assert "security-events: write" not in health_job
    assert "actions: write" not in health_job
    assert "\n    permissions:\n      contents: read\n      issues: write\n    steps:\n" in health_job
    assert "needs.snapshot.result != 'success'" in health_job
    assert "needs.monitor.result != 'success'" in health_job
    assert "github.run_attempt" in health_job
    assert 'export PATH="$RUNNER_TEMP/verity-tools:$PATH"' in monitor
    assert "verity-image-dashboard/v1" in dashboard_script


    jq_setup = (ROOT / ".github/actions/setup-jq/action.yaml").read_text(encoding="utf-8")
    assert all("squawk" not in text.lower() for text in (monitor, monitor_script, jq_setup))
    assert "jq-1.8.2/jq-linux-amd64" in jq_setup
    assert "b1c22172dd303f3be49e935aa56aa48a8b7a46e0bc838b4997d3bb451495870f" in jq_setup
    assert '"$tools/jq" | sha256sum --check' in jq_setup
    assert "GITHUB_PATH" not in jq_setup
    assert "$RUNNER_TEMP/verity-tools" in jq_setup
    assert "squawk-tools" not in jq_setup
    assert json.loads((ROOT / "devbox.json").read_text(encoding="utf-8"))["packages"]["jq"] == "1.8.2"

    # Exact assignment lines, so the verified publisher cannot be widened to a
    # prefix, a suffix, or a second identity.
    assert [
        line for line in monitor_script.splitlines()
        if line.startswith(("identity=", "identity_regexp=", "issuer="))
    ] == [
        "identity_regexp='" + MONITOR_IDENTITY_REGEXP.removeprefix("identity_regexp=") + "'",
        "issuer='" + ISSUER_ASSIGNMENT.removeprefix("issuer=") + "'",
    ]
    assert "--certificate-identity-regexp" in monitor_script
    assert '--certificate-identity "' not in monitor_script
    assert "cosign verify-attestation --type spdxjson" in monitor_script
    assert monitor_script.index("grype db update") < monitor_script.index(
        'grype "sbom:$predicate"'
    )
    assert "for arch in amd64 arm64; do" in monitor_script
    assert '--arg suffix "-verity-platform-$arch"' in monitor_script
    # A missing platform SBOM is fatal, but republishing a reproducible digest
    # appends verified attestations, so the newest SBOM is the one evaluated.
    assert 'if length == 0 then error("no \\($suffix) SPDX predicate")' in monitor_script
    assert 'sort_by(.creationInfo.created // "") | last' in monitor_script
    assert "if ((selected == 0)); then" in monitor_script
    assert ".schemaVersion == 2 and (.images | length > 0)" in monitor_script
    assert "grype db status --output json" in monitor_script
    assert 'archive_checksum=$(jq -er' in monitor_script
    assert 'capture("[?&]checksum=sha256%3A' in monitor_script
    assert ".inputDigest" in monitor_script
    assert "database: $database[0]" in monitor_script
    assert "export GRYPE_DB_AUTO_UPDATE=false" in monitor_script
    assert 'if [[ "$final_db_checksum" != "$local_db_checksum" ]]; then' in monitor_script


    assert all(command not in monitor_script for command in ("gh ", "docker ", "curl "))

    assert "# Parity with scripts/evaluate_scan_gate.sh: a named fix version" in monitor_sarif
    assert 'fix.get("versions") or [] if version' in monitor_sarif
    assert "if not finding.fixed or untagged.included(match):\n                    continue" in monitor_sarif
    assert "from untagged_go_modules import PolicyError, UntaggedFixes" in monitor_sarif
    assert "if len(identities) != 1:" in monitor_sarif
    assert "monitor shard mixed vulnerability databases" in monitor_sarif
    assert '"findings": [finding.report_record() for finding in ordered]' in monitor_sarif
    assert "platformFixes" in monitor_sarif
    assert "Apply compatible image inputs" in monitor_sarif
    assert "Rebuild every affected image" not in monitor_sarif
    assert "monitor scan database {key} does not match" in monitor_sarif


    # Monitoring observes published artifacts and cannot change the image matrix.
    assert ".github/workflows/monitor.yaml" not in gen_matrix.GLOBAL_PATHS
    assert "scripts/monitor_sboms.sh" not in gen_matrix.GLOBAL_PATHS
    assert "scripts/build_monitor_sarif.py" not in gen_matrix.GLOBAL_PATHS
    assert "scripts/build_monitor_inventory.py" not in gen_matrix.GLOBAL_PATHS
    assert "scripts/select_monitor_shards.py" not in gen_matrix.GLOBAL_PATHS
    assert "scripts/build_image_dashboard.py" not in gen_matrix.GLOBAL_PATHS
    assert ".github/workflows/security-floor-automerge.yaml" not in gen_matrix.GLOBAL_PATHS
    assert "scripts/validate_security_floor_pr.py" not in gen_matrix.GLOBAL_PATHS
    assert "BODY_LIMIT: Final = 60 * 1024" in dashboard_script
    assert "report shard indices must be unique and exactly 0 through 7" in dashboard_script
    assert "monitor reports contain mixed catalogs" in dashboard_script
    assert "monitor reports contain mixed Grype identities" in dashboard_script
    assert "[ ]" not in dashboard_script
    assert not (ROOT / "scripts/validate_squawk_reconciliation.jq").exists()

    publish_workflow = (ROOT / ".github/workflows/publish.yaml").read_text(encoding="utf-8")
    publish_job = publish_workflow.split("\n  publish:\n", maxsplit=1)[1]
    caller_publish_job = between(workflow, "\n  publish:\n", "\n  build-gate:\n")
    matrix_job = between(workflow, "\n  matrix:\n", "\n  validate:\n")
    validate_job = between(workflow, "\n  validate:\n", "\n  stall-guard:\n")
    stall_guard_job = between(workflow, "\n  stall-guard:\n", "\n  publish:\n")
    build_gate_job = between(workflow, "\n  build-gate:\n", "\n  catalog-catch-up:\n")
    catalog_catch_up_job = workflow.split("\n  catalog-catch-up:\n", maxsplit=1)[1]
    deploy_job = catalog.split("\n  deploy:\n", maxsplit=1)[1]
    assert runner(matrix_job) == f"{RUNS_ON_PREFIX}matrix/runner=1cpu-linux-x64/spot=false"
    assert runner(validate_job) == (
        f"{RUNS_ON_PREFIX}validate-${{{{ strategy.job-index }}}}/"
        "family=c8i.*+m8i.*/cpu=32/ram=64+128/image=ubuntu24-full-x64/volume=100gb:gp3/"
        "extras=otel"
    )
    assert "          smoke-before-scan: ${{ matrix.track == 'wolfi' }}\n" in validate_job
    assert "smoke-before-scan:" not in publish_job
    containerd_snapshotter_step = (
        "      - name: Enable Docker containerd snapshotter\n"
        "        if: matrix.track == 'patched'\n"
        "        run: |\n"
        "          printf '%s\\n' "
        "'{\"features\":{\"containerd-snapshotter\":true}}' | sudo tee "
        "/etc/docker/daemon.json\n"
        "          sudo systemctl restart docker\n"
    )
    assert containerd_snapshotter_step in validate_job
    assert containerd_snapshotter_step in publish_job
    assert runner(stall_guard_job) == f"{RUNS_ON_PREFIX}stall-guard/runner=1cpu-linux-x64/spot=false"
    assert runner(publish_job) == (
        f"{RUNS_ON_PREFIX}publish-${{{{ strategy.job-index }}}}/"
        "family=c8i.*+m8i.*/cpu=32/ram=64+128/image=ubuntu24-full-x64/volume=200gb:gp3/"
        "extras=otel/spot=false"
    )
    assert runner(build_gate_job) == f"{RUNS_ON_PREFIX}build-gate/runner=1cpu-linux-x64/spot=false"
    assert runner(catalog_catch_up_job) == f"{RUNS_ON_PREFIX}catalog-catch-up/runner=1cpu-linux-x64"
    assert runner(catalog) == f"{RUNS_ON_PREFIX}catalog/runner=4cpu-linux-x64"
    assert runner(deploy_job) == f"{RUNS_ON_PREFIX}deploy/runner=4cpu-linux-x64"
    assert runner(lint) == f"{RUNS_ON_PREFIX}lint/runner=4cpu-linux-x64"
    assert runner(snapshot_job) == f"{RUNS_ON_PREFIX}snapshot/runner=1cpu-linux-x64/spot=false"
    assert runner(monitor_job) == (
        f"{RUNS_ON_PREFIX}monitor-${{{{ matrix.shard }}}}/runner=4cpu-linux-x64/spot=false"
    )
    assert runner(dashboard_job) == f"{RUNS_ON_PREFIX}dashboard/runner=1cpu-linux-x64/spot=false"
    assert "\n    timeout-minutes: 300\n" in publish_job and "\n    timeout-minutes: 60\n" in validate_job
    assert "\n    timeout-minutes: 10\n" in matrix_job
    assert "\n    timeout-minutes: 10\n" in build_gate_job
    assert "\n    timeout-minutes: 15\n" in catalog_catch_up_job

    # The arm64 compile is the only emulation-heavy step; it runs natively and
    # hands signed packages to the per-image jobs. A failed native row must leave
    # its image row to fail on the missing artifact, never skip unrelated images.
    native_job = between(workflow, "\n  native-arm64:\n", "\n  validate:\n")
    assert runner(native_job) == (
        f"{RUNS_ON_PREFIX}native-arm64-${{{{ strategy.job-index }}}}/"
        "family=c8g.*+m8g.*/cpu=32/ram=64+128/image=ubuntu24-full-arm64/volume=100gb:gp3/"
        "extras=otel"
    )
    assert "    needs: matrix\n" in native_job
    assert "fromJSON(needs.matrix.outputs.native).include[0] != null" in native_job
    assert "github.event_name != 'merge_group' &&" in native_job
    assert "      fail-fast: false\n" in native_job
    assert "scripts/install_image_tools.sh apk\n" in native_job
    assert '          NATIVE_ARM64_ONLY: "true"\n' in native_job
    assert '[[ "$(uname -m)" == aarch64 ]]\n' in native_job
    assert "\n    permissions:\n      contents: read\n" in native_job
    assert "\n    timeout-minutes: 60\n" in native_job
    assert "id-token" not in native_job and "packages: write" not in native_job
    assert "qemu" not in native_job.lower()
    assert "name: native-arm64-${{ matrix.name }}-${{ matrix.tag_version }}\n" in native_job
    assert "select(.source_built)" in matrix_job
    # Dependabot bumps the pinned SHA; enforce pinning, not a specific release.
    download_step = re.compile(
        re.escape(
            "      - name: Download native arm64 packages\n"
            "        if: matrix.source_built\n"
            "        uses: actions/download-artifact@"
        )
        + r"[0-9a-f]{40}  # v\S+\n"
        + re.escape(
            "        with:\n"
            "          name: native-arm64-${{ matrix.name }}-${{ matrix.tag_version }}\n"
            "          path: native-arm64\n"
        )
    )
    for consumer in (validate_job, publish_job):
        download = download_step.search(consumer)
        assert download
        assert "          PREBUILT_ARM64: ${{ matrix.source_built && 'native-arm64' || '' }}\n" in consumer
        assert download.start() < consumer.index("      - name: Build candidate\n")
    for scheduler in (validate_job, caller_publish_job):
        assert "      !cancelled() && needs.matrix.result == 'success' &&\n" in scheduler
    assert "    needs: [matrix, native-arm64]\n" in validate_job
    assert "    needs: [matrix, native-arm64]\n" in caller_publish_job

    assert "needs: matrix\n" in stall_guard_job
    assert (
        "\n    permissions:\n"
        "      actions: write\n"
        "      contents: read\n"
        in stall_guard_job
    )
    # It must outlive every job it watches; publish on main is capped at 300 minutes.
    assert "\n    timeout-minutes: 310\n" in stall_guard_job
    assert "github.event_name != 'merge_group' &&" in stall_guard_job
    assert "fromJSON(needs.matrix.outputs.images).include[0] != null" in stall_guard_job
    guard_script = stall_guard_job.split("        run: |\n", maxsplit=1)[1]
    assert 'scripts/cancel_stalled_jobs.sh || status=$?\n' in guard_script
    assert '[[ "$status" -eq 0 ]] && break\n' in guard_script
    assert '[[ "$status" -eq 42 ]] || exit "$status"\n' in guard_script

    assert (
        "    if: >-\n"
        "      always() && github.event_name == 'push' && github.ref == 'refs/heads/main' &&\n"
        "      needs.build-gate.result == 'failure'\n"
        "    needs: build-gate\n"
        in catalog_catch_up_job
    )
    assert (
        "\n    permissions:\n"
        "      actions: write\n"
        "      contents: read\n"
        in catalog_catch_up_job
    )
    assert "          fetch-depth: 0\n" in catalog_catch_up_job
    assert "scripts/dispatch_catalog_catchup.sh\n" in catalog_catch_up_job
    assert (
        "\n    concurrency:\n"
        "      group: publish-${{ matrix.owner }}-${{ matrix.name }}-${{ matrix.tag_version }}-${{ matrix.flavor }}\n"
        "      cancel-in-progress: false\n"
    ) in publish_job
    check_slsa_l3_publish(workflow, caller_publish_job, publish_workflow, publish_job, action)

    assert (
        "    if: >-\n"
        "      github.ref == 'refs/heads/main' &&\n"
        "      (github.event_name == 'push' ||\n"
        "      github.event_name == 'workflow_dispatch' ||\n"
        "      (github.event_name == 'workflow_run' && github.event.workflow_run.head_branch == 'main')\n"
        "      )\n"
        in catalog
    )
    assert "github.event.workflow_run.conclusion" not in catalog
    discovery_step = between(
        catalog,
        "      - name: Discover build runs\n",
        "\n      - name: Download and validate build batches\n",
    )
    assert 'status=$(jq -r .status <<<"$metadata")\n' in discovery_step
    assert '"$status" != completed' in discovery_step
    assert '"$conclusion" != success && "$conclusion" != failure && "$conclusion" != cancelled' in discovery_step
    assert 'Run %s (id %s) is not terminal; catalog unchanged.' in discovery_step
    assert 'select(.name == "build-report" and .expired == false)' in discovery_step
    assert 'query="branch=main&per_page=100"' in discovery_step
    assert '"repos/${REPOSITORY}/actions/workflows/build.yaml/runs?${query}"' in discovery_step
    assert "      - scripts/gh_api_backoff.sh\n" in catalog
    assert "status=completed" not in discovery_step
    assert "gh_api --paginate" in discovery_step
    assert "gh api " not in discovery_step
    assert '.head_repository.full_name == $repository' in discovery_step
    assert "      - scripts/catalog_reconciliation.jq\n" in catalog
    assert "--from-file scripts/catalog_reconciliation.jq" in discovery_step
    assert '.source.consumedRuns // empty' in discovery_step
    assert 'published_at=$(jq -r .publishedAt previous.json)' in discovery_step
    assert '.updated_at <= $cutoff' in discovery_step
    assert '--argjson ledger "$consumed_runs"' in discovery_step
    assert 'forced_metadata=$explicit_metadata' in discovery_step
    assert 'git merge-base --is-ancestor "$source_sha" HEAD' in discovery_step
    assert discovery_step.count('validate_identity "$metadata"') == 1
    # Only candidates may be deferred for a commit newer than the checkout; the
    # explicit run and every other identity failure stay fatal.
    assert 'validate_terminal "$explicit_metadata"\n' in discovery_step
    assert 'validate_terminal "$metadata" "$deferrable" || identity=$?' in discovery_step
    assert 'if [[ "$run_id" == "$explicit_run_id" ]]; then\n              deferrable=\n' in discovery_step
    assert "::notice title=Build run deferred::" in discovery_step
    assert discovery_step.count("failed identity validation: %s.") == 2
    assert '"$updated_at" > "$hold_after"' in discovery_step
    assert 'jq -s . "$RUNNER_TEMP/reconciliation.ndjson" > reconciliation.json' in discovery_step
    assert 'run_attempt' in discovery_step
    assert 'consumedRuns: .' in discovery_step
    assert 'printf \'ready=false\\n\' >> "$GITHUB_OUTPUT"' in discovery_step
    assert '"$EVENT" == workflow_dispatch && -n "$DISPATCH_RUN_ID"' in discovery_step
    assert 'Run %s has no build-report artifact.' in discovery_step
    assert 'missing_scans=$(jq -c --argjson available "$available_scans"' in discovery_step
    assert 'Build report deferred' in discovery_step
    reported_images = {
        "images": [
            {"name": "healthy", "version": "1"},
            {"name": "incomplete", "version": "2"},
        ]
    }
    missing_scans = subprocess.run(
        [
            "jq",
            "-c",
            "--argjson",
            "available",
            '["scan-healthy-1"]',
            '[.images[] | "scan-\\(.name)-\\(.version)"] | unique | . - $available',
        ],
        check=True,
        capture_output=True,
        input=json.dumps(reported_images),
        text=True,
    )
    assert json.loads(missing_scans.stdout) == ["scan-incomplete-2"]

    legacy_runs = [
        {
            "id": 10,
            "run_attempt": 1,
            "status": "completed",
            "updated_at": "2026-09-09T01:00:00Z",
        },
        {
            "id": 11,
            "run_attempt": 1,
            "status": "completed",
            "updated_at": "2026-09-09T02:00:00Z",
        },
        {
            "id": 12,
            "run_attempt": 1,
            "status": "completed",
            "updated_at": "2026-09-09T04:00:00Z",
        },
    ]
    legacy_ledger = subprocess.run(
        [
            "jq",
            "-c",
            "--arg",
            "cutoff",
            "2026-09-09T02:30:00Z",
            "--arg",
            "source",
            "11",
            (
                "reduce (.[] | select(.status == \"completed\" and "
                ".updated_at <= $cutoff)) as $run "
                "({($source): 1}; .[($run.id | tostring)] = $run.run_attempt)"
            ),
        ],
        check=True,
        capture_output=True,
        input=json.dumps(legacy_runs),
        text=True,
    )
    consumed_legacy = json.loads(legacy_ledger.stdout)
    assert consumed_legacy == {"10": 1, "11": 1}
    assert reconciliation_plan(legacy_runs, consumed_legacy) == {
        "candidates": [legacy_runs[2]]
    }
    rerun_after_migration = {
        **legacy_runs[0],
        "run_attempt": 2,
        "updated_at": "2026-09-09T03:00:00Z",
    }
    assert reconciliation_plan(
        [rerun_after_migration, legacy_runs[2]], consumed_legacy
    ) == {"candidates": [rerun_after_migration, legacy_runs[2]]}

    at_frontier_rerun = {
        "id": 11,
        "run_attempt": 2,
        "status": "completed",
        "updated_at": "2026-09-09T02:00:00Z",
    }
    assert reconciliation_plan([at_frontier_rerun], {"11": 1}) == {
        "candidates": [at_frontier_rerun]
    }

    below_frontier_rerun = {
        "id": 10,
        "run_attempt": 2,
        "status": "completed",
        "updated_at": "2026-09-09T03:00:00Z",
    }
    later_trigger = {
        "id": 12,
        "run_attempt": 1,
        "status": "completed",
        "updated_at": "2026-09-09T04:00:00Z",
    }
    evicted_rerun_trigger = reconciliation_plan(
        [below_frontier_rerun, later_trigger], {"10": 1, "11": 1}
    )
    assert evicted_rerun_trigger == {
        "candidates": [below_frontier_rerun, later_trigger]
    }

    higher_id_finished_first = {
        "id": 11,
        "run_attempt": 1,
        "status": "completed",
        "updated_at": "2026-09-09T02:00:00Z",
    }
    completion_order = reconciliation_plan(
        [below_frontier_rerun, higher_id_finished_first], {"10": 1}
    )
    assert completion_order == {
        "candidates": [higher_id_finished_first, below_frontier_rerun]
    }

    forced_reapply = reconciliation_plan(
        [below_frontier_rerun], {"10": 2}, forced=below_frontier_rerun
    )
    assert forced_reapply == {"candidates": [below_frontier_rerun]}
    assert reconciliation_plan(
        [{**later_trigger, "status": "in_progress"}], {"10": 1, "11": 1}
    ) == {"candidates": []}

    reconciliation_filter = (ROOT / "scripts/catalog_reconciliation.jq").read_text(
        encoding="utf-8"
    )
    assert 'sort_by(.updated_at, .id, .run_attempt)' in reconciliation_filter
    assert '$ledger[(.id | tostring)]' in reconciliation_filter

    batch_step = between(
        catalog,
        "      - name: Download and validate build batches\n",
        "\n      - name: Generate expected images\n",
    )
    assert 'done < <(jq -c \'.[]\' reconciliation.json)' in batch_step
    assert 'python3 scripts/download_run_artifact.py \\' in batch_step
    assert '"$REPOSITORY" "$run_id" build-report "$destination/report"' in batch_step
    assert '"$REPOSITORY" "$run_id" "$artifact" "$destination/scans/$artifact"' in batch_step
    assert "[.images[] | \"scan-\\(.name)-\\(.version)\"] | unique[]" in batch_step

    catalog_step = between(
        catalog,
        "      - name: Generate catalog\n",
        "\n\n      - name: Preserve current catalog\n",
    )
    download_catalog_step = between(
        catalog,
        "      - name: Download current catalog\n",
        "\n      - name: Discover build runs\n",
    )
    assert "https://tektum.github.io/verity-images/catalog.json" in catalog
    assert "check-jsonschema --schemafile docs/catalog.schema.json previous.json" in catalog
    assert "      - name: Check out source revision\n" not in catalog
    assert catalog.index("      - name: Download current catalog\n") < catalog.index(
        "      - name: Discover build runs\n"
    ) < catalog.index("      - name: Download and validate build batches\n") < catalog.index(
        "      - name: Generate expected images\n"
    ) < catalog.index("      - name: Generate catalog\n")
    assert "devbox --quiet run -- sh -c 'python3 scripts/gen_matrix.py --all > expected-images.json'" in catalog
    assert "for report in reports/report-*.json; do" in workflow
    assert "length == 1 and" in workflow
    assert "(.[0].name + \"-\" + .[0].version == $expected)" in workflow
    assert '$event == "pull_request"' in workflow
    assert ".[0].digest == \"local\"" in workflow
    assert '"inputDigest", "name", "runId", "runUrl", "scan", "sourceCommit"' in workflow
    assert 'hashFiles(\'reports/report-*.json\') != \'\'' in build_gate_job
    assert 'hashFiles(\'build-report.json\') != \'\'' in build_gate_job
    assert "reports/report-*.json > build-report.json" in workflow
    assert (
        "      github.event_name != 'merge_group' &&\n"
        "      github.ref != 'refs/heads/main' &&\n"
        "      fromJSON(needs.matrix.outputs.images).include[0] != null\n"
    ) in validate_job
    assert build_gate_job.count("github.event_name != 'merge_group'") == 3
    assert build_gate_job.count("fromJSON(needs.matrix.outputs.images).include[0] != null") == 3

    build_gate_script = workflow.split("\n  build-gate:\n", maxsplit=1)[1].split(
        "\n\n      - name:", maxsplit=1
    )[0].split("        run: |\n", maxsplit=1)[1]
    for event, ref, images, validate, publish, expected, *rest in (
        ("pull_request", "refs/pull/1/merge", '{"include":[{}]}', "success", "failure", 0),
        (
            "merge_group",
            "refs/heads/gh-readonly-queue/main/pr-111-f4fd989828677e72f1bdfee557636db67af25f5f",
            '{"include":[{}]}',
            "skipped",
            "skipped",
            0,
        ),
        ("merge_group", "refs/heads/main", '{"include":[{}]}', "success", "skipped", 1),
        ("push", "refs/heads/main", '{"include":[{}]}', "success", "success", 0),
        ("workflow_dispatch", "refs/heads/main", '{"include":[{}]}', "skipped", "success", 0),
        ("pull_request", "refs/pull/1/merge", '{"include":[{}]}', "failure", "success", 1),
        ("push", "refs/heads/main", '{"include":[{}]}', "success", "failure", 0),
        ("push", "refs/heads/main", '{"include":[{}]}', "success", "cancelled", 1),
        ("workflow_dispatch", "refs/heads/main", '{"include":[{}]}', "skipped", "cancelled", 1),
        ("push", "refs/heads/main", '{"include":[{}]}', "success", "failure", 1, "cancelled"),
        ("push", "refs/heads/main", '{"include":[]}', "failure", "failure", 0),
    ):
        native = rest[0] if rest else "success"
        result = subprocess.run(
            ["bash", "-c", build_gate_script],
            check=False,
            capture_output=True,
            env={
                **os.environ,
                "EVENT": event,
                "GITHUB_REF": ref,
                "IMAGE_COUNT": str(len(json.loads(images)["include"])),
                "MATRIX_RESULT": "success",
                "VALIDATE_RESULT": validate,
                "PUBLISH_RESULT": publish,
                "NATIVE_RESULT": native,
            },
        )
        assert result.returncode == expected

    assert (
        '          if [[ "$status" == 200 ]]; then\n'
        "            devbox run -- check-jsonschema --schemafile docs/catalog.schema.json previous.json\n"
        in download_catalog_step
    )
    assert '          elif [[ "$status" == 404 ]]; then\n' in download_catalog_step
    assert '"$MODE" == packages' in download_catalog_step
    assert download_catalog_step.count("        run: |\n") == 1
    catalog_script = catalog_step.split("        run: |\n", maxsplit=1)[1]
    assert catalog_step.count("        run: |\n") == 1
    assert 'done < <(jq -c \'.[]\' reconciliation.json)' in catalog_script
    assert 'current=previous.json' in catalog_script
    assert "'.[0] + {source: .[1]}'" in catalog_script
    assert 'cp "$current" catalog.json' in catalog_script
    assert '"$current" "$output" "$run_id" "$run_url" "$source_sha" "$published_at"' in catalog_script
    assert "catalog.json catalog-source.json > sourced-catalog.json" in catalog_script
    assert BOOTSTRAP_INVENTORY_COMMAND in shell_commands(catalog_script)
    assert CATALOG_JQ_COMMAND in shell_commands(catalog_script)
    assert "${{ steps.source.outputs." not in catalog
    assert "steps.artifacts.outputs.ready" not in catalog
    catalog_schema = json.loads(
        (ROOT / "docs/catalog.schema.json").read_text(encoding="utf-8")
    )
    consumed_runs_schema = catalog_schema["properties"]["source"]["properties"][
        "consumedRuns"
    ]
    assert consumed_runs_schema["propertyNames"]["pattern"] == "^[0-9]+$"
    assert consumed_runs_schema["additionalProperties"] == {
        "type": "integer",
        "minimum": 1,
    }
    inventory_filter = (ROOT / "scripts/catalog_inventory.jq").read_text(encoding="utf-8")
    assert "cat > inventory-filter.jq <<'EOF'" not in catalog
    assert "(.[1].include | map([.name, .tag_version])) as $expected" in inventory_filter
    # A superseded identity may only remain while no expected version of the same
    # image has been published, so an authority change cannot prune a live entry.
    assert "($expected | any(.[0] == $image.name))" in inventory_filter
    assert CATALOG_INVENTORY_COMMAND in shell_commands(catalog_script)

    check_lock_refresh_policy(workflow)
    check_download_retries()
    check_matrix_file_handoff(workflow)
    check_agent_review_revision()


if __name__ == "__main__":
    main()
