#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.13"
# dependencies = []
# ///
# How to run:
#   uv run scripts/test_gen_matrix.py

from pathlib import Path
import json
import os
import re
import subprocess
from datetime import UTC, datetime, timedelta
from shutil import copytree
from tempfile import TemporaryDirectory
from typing import Final
from unittest.mock import patch

import gen_matrix

REGISTRIES: Final = ("docker.io", "registry.k8s.io", "docker.elastic.co", "ghcr.io")
REJECTED_REGISTRIES: Final = (
    "docker.io.example",
    "registry.k8s.io.example",
    "docker.elastic.co.example",
    "ghcr.io.example",
    "quay.io",
)


def source_is_valid(path: Path, registry: str) -> bool:
    path.write_text(
        f"image: {registry}/example/image:1\n"
        f"digest: sha256:{'0' * 64}\n"
        "platforms: [linux/amd64, linux/arm64]\n",
        encoding="utf-8",
    )
    try:
        gen_matrix.parse_source(path)
    except gen_matrix.MetadataError:
        return False
    return True


def write_image(
    directory: Path,
    *,
    name: str,
    versions: str,
    package_version: str | None = None,
    version_literal: str | None = None,
    upstream_version: str | None = None,
) -> Path:
    (directory / "tests").mkdir(parents=True)
    (directory / "tests/test.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    (directory / "apko.yaml").write_text("contents:\n  packages:\n    - busybox\n", encoding="utf-8")
    metadata = directory / "metadata.yaml"
    metadata.write_text(
        f"name: {name}\ntrack: wolfi\ndescription: Example.\n"
        f"upstream: https://example.com/\nversions: [{versions}]\nenabled: true\n",
        encoding="utf-8",
    )
    if package_version is None and version_literal is None:
        (directory / "apko.lock.json").write_text("{}\n", encoding="utf-8")
        return metadata
    literal = f'"{package_version}"' if version_literal is None else version_literal
    variables = "" if upstream_version is None else f"vars:\n  upstream-version: {upstream_version}\n"
    (directory / "melange.yaml").write_text(
        f"package:\n  name: {name}\n  version: {literal}\n  epoch: 0  # remediation\n{variables}"
        "pipeline:\n  - uses: git-checkout\n    with:\n      tag: v${{package.version}}\n",
        encoding="utf-8",
    )
    return metadata


def apko_lock(**packages: str) -> str:
    """An apko.lock.json that installs each package at its APK version on both architectures."""
    entries = [
        {"name": name, "version": version, "architecture": architecture}
        for name, version in packages.items()
        for architecture in ("x86_64", "aarch64")
    ]
    return json.dumps({"version": "v1", "contents": {"packages": entries}}, indent=2) + "\n"


def derived_version(root: Path, index: int, **arguments: str | None) -> str:
    directory = root / "images" / f"example-{index}"
    return gen_matrix.parse_metadata(write_image(directory, **arguments)).versions[0]


def rejected_version(root: Path, index: int, **arguments: str | None) -> str:
    directory = root / "images" / f"rejected-{index}"
    try:
        gen_matrix.parse_metadata(write_image(directory, **arguments))
    except gen_matrix.MetadataError as error:
        return str(error)
    raise AssertionError(f"invalid image {index} was accepted")


def check_version_derivation() -> None:
    with TemporaryDirectory() as temporary_directory:
        root = Path(temporary_directory)
        # A minor stream transition follows melange without a metadata edit.
        assert derived_version(root, 1, name="etcd", versions="3.6", package_version="3.7.1") == "3.7"
        # Declared granularity is preserved: exact, major.minor, and major channels.
        assert derived_version(root, 2, name="gitea", versions="1.24.7", package_version="1.27.2") == "1.27.2"
        assert derived_version(root, 3, name="valkey", versions="9.0", package_version="9.1.1") == "9.1"
        assert derived_version(root, 4, name="deno", versions="2", package_version="2.9.4") == "2"
        # A literal channel stays literal for a source-built image and for pure APKO.
        assert derived_version(root, 5, name="configmap-reload", versions="latest", package_version="0.15.0") == "latest"
        assert derived_version(root, 6, name="static", versions="wolfi") == "wolfi"
        assert derived_version(root, 7, name="go", versions="1.26") == "1.26"
        # APK version syntax differs from upstream syntax, so metadata stays authoritative.
        assert (
            derived_version(
                root,
                8,
                name="tidb",
                versions="9.0.0-beta.1",
                package_version="9.0.0_beta1",
                upstream_version="26.3.10",
            )
            == "9.0.0-beta.1"
        )
        # APK-only version syntax without the documented exception is rejected.
        assert "declare vars.upstream-version" in rejected_version(
            root, 9, name="tidb", versions="9.0.0", package_version="9.0.0_beta1"
        )

        # A nested directory owns its stream, so a derived version must stay inside it.
        stream = root / "images/kubectl/1.35"
        assert gen_matrix.parse_metadata(
            write_image(stream, name="kubectl", versions="1.35", package_version="1.35.7")
        ).versions == ("1.35",)
        drifted = root / "images/kubectl/1.34"
        try:
            gen_matrix.parse_metadata(write_image(drifted, name="kubectl", versions="1.34", package_version="1.36.0"))
        except gen_matrix.MetadataError as error:
            assert str(error).endswith("version 1.36 must stay inside the 1.34 stream directory")
        else:
            raise AssertionError("a stream directory accepted a foreign version")

        # Every valid YAML scalar form of package.version is read, including a
        # single-quoted value and an unquoted value with an inline comment.
        assert derived_version(root, 10, name="quoted", versions="1.2", version_literal="'1.2.3'") == "1.2"
        assert derived_version(root, 11, name="commented", versions="1.2.3", version_literal="1.2.3 # pinned") == "1.2.3"
        assert derived_version(root, 12, name="both", versions="1.2", version_literal='"1.2.3"  # pinned') == "1.2"


def check_source_bump_matrix() -> None:
    # A Renovate melange-only bump, in the shape of etcd 3.6.14 -> 3.7.1: the
    # metadata channel stays [3.6] and the matrix must publish 3.7 anyway. The
    # fixture is synthetic on purpose, so a later real etcd release cannot turn
    # this regression into a silent no-op.
    with TemporaryDirectory() as temporary_directory:
        root = Path(temporary_directory)
        image = root / "images/etcd"
        metadata = write_image(image, name="etcd", versions="3.6", package_version="3.6.14")
        declared = metadata.read_bytes()
        with patch.object(gen_matrix, "ROOT", root):
            before = gen_matrix.generate(None)["include"]
            (image / "melange.yaml").write_text(
                (image / "melange.yaml").read_text(encoding="utf-8").replace('"3.6.14"', '"3.7.1"'),
                encoding="utf-8",
            )
            entries = gen_matrix.generate(None)["include"]
        assert [(entry["version"], entry["tag_version"]) for entry in before] == [("3.6", "3.6")]
        assert [(entry["version"], entry["tag_version"]) for entry in entries] == [("3.7", "3.7")]
        assert metadata.read_bytes() == declared

    # The derived channel names the build report, the scan bundle, and the report
    # version that the build-gate summary table renders, so that bump reports 3.7
    # with report-etcd-3.7 and scan-etcd-3.7 instead of a stale 3.6.
    build = (gen_matrix.ROOT / ".github/workflows/build.yaml").read_text(encoding="utf-8") + (
        gen_matrix.ROOT / ".github/workflows/publish.yaml"
    ).read_text(encoding="utf-8")
    action = (gen_matrix.ROOT / ".github/actions/publish-image/action.yaml").read_text(encoding="utf-8")
    entry = entries[0]
    assert build.count("name: report-${{ matrix.name }}-${{ matrix.tag_version }}") == 2
    assert build.count("tag-version: ${{ matrix.tag_version }}") == 2
    assert build.count("VERSION: ${{ matrix.tag_version }}") == 2
    assert "name: scan-${{ inputs.image-name }}-${{ inputs.tag-version }}" in action
    assert (
        f"report-{entry['name']}-{entry['tag_version']}",
        f"scan-{entry['name']}-{entry['tag_version']}",
    ) == ("report-etcd-3.7", "scan-etcd-3.7")


def check_publish_targets() -> None:
    # Each case adds one image next to images/nginx that tries to publish as nginx or elsewhere.
    for directory, name, version, owner, message in (
        ("images/kustomize", "nginx", "99", "tektum", "name must be kustomize, not nginx"),
        ("patched/nginx", "nginx", "99", "tektum", "name nginx already belongs to images/nginx"),
        ("images/nginx/1.31", "nginx", "1.31", "tektum", "nginx:1.31 is already published by images/nginx"),
        # images/nginx is the newest stream with `major`, so it also moves `1` and `latest`.
        ("images/nginx/1", "nginx", "1", "tektum", "nginx:1 is already published by images/nginx"),
        ("images/nginx/latest", "nginx", "latest", "tektum", "nginx:latest is already published by images/nginx"),
        ("images/kustomize", "kustomize", "5.8", "other", "owner must be tektum, not other"),
        ("images/postgres/17", "postgres", "17", "tektum", "name must be postgres-17-trixie, not postgres"),
        ("images/postgres/17", "postgres-17-trixie", "17", "tektum", None),
        ("images/nginx/1.30", "nginx", "1.30", "tektum", None),
    ):
        with TemporaryDirectory() as temporary_directory:
            root = Path(temporary_directory)
            nginx = write_image(root / "images/nginx", name="nginx", versions="1.31")
            nginx.write_text(nginx.read_text(encoding="utf-8") + 'major: "1"\n', encoding="utf-8")
            metadata = write_image(root / directory, name=name, versions=version)
            metadata.write_text(metadata.read_text(encoding="utf-8") + f"owner: {owner}\n", encoding="utf-8")
            with patch.object(gen_matrix, "ROOT", root):
                try:
                    gen_matrix.generate(None)
                except gen_matrix.MetadataError as error:
                    assert str(error) == f"{directory}: {message}"
                else:
                    assert message is None, f"{directory} was accepted as {owner}/{name}:{version}"


def check_major_tag() -> None:
    # `major` opts in to a floating major tag whose value is derived, so it can
    # never point at a different major than the published version.
    with TemporaryDirectory() as temporary_directory:
        root = Path(temporary_directory)
        image = root / "images/gitea"
        metadata = write_image(image, name="gitea", versions="1.24.7", package_version="1.27.2")
        metadata.write_text(metadata.read_text(encoding="utf-8") + 'major: "1"\n', encoding="utf-8")
        with patch.object(gen_matrix, "ROOT", root):
            entries = gen_matrix.generate(None)["include"]
            assert [(entry["version"], entry["major"], entry["latest"]) for entry in entries] == [
                ("1.27.2", "1", True)
            ]
            # A cross-major bump must not keep publishing the stale `1` tag.
            (image / "melange.yaml").write_text(
                (image / "melange.yaml").read_text(encoding="utf-8").replace('"1.27.2"', '"2.0.0"'),
                encoding="utf-8",
            )
            try:
                gen_matrix.generate(None)
            except gen_matrix.MetadataError as error:
                assert str(error).endswith("major 1 must be the major component of the published version 2.0.0")
            else:
                raise AssertionError("a stale floating major tag was accepted")


def check_flavor_only_melange() -> None:
    # A directory whose only recipe is a flavor helper has no source version, so
    # its metadata channel stays authoritative.
    with TemporaryDirectory() as temporary_directory:
        root = Path(temporary_directory)
        image = root / "images/go/1.26"
        metadata = write_image(image, name="go", versions="1.26")
        (image / "fips.melange.yaml").write_text(
            'package:\n  name: go-fips-activation\n  version: "1.0.0"\n  epoch: 0\n', encoding="utf-8"
        )
        assert gen_matrix.parse_metadata(metadata).versions == ("1.26",)


def check_source_built_flag() -> None:
    # Only a local melange recipe needs a native arm64 compile job; a flavor
    # helper recipe applies to its own flavor alone, as in build_candidate.sh.
    with TemporaryDirectory() as temporary_directory:
        root = Path(temporary_directory)
        pure = root / "images/pure"
        write_image(pure, name="pure", versions="1")
        recipe = root / "images/recipe"
        write_image(recipe, name="recipe", versions="1", package_version="1.2.3")
        helper = root / "images/helper"
        write_image(helper, name="helper", versions="1")
        (helper / "fips.melange.yaml").write_text("package:\n  name: helper\n", encoding="utf-8")
        assert not gen_matrix.is_source_built(pure, "plain")
        assert gen_matrix.is_source_built(recipe, "plain")
        assert gen_matrix.is_source_built(helper, "fips")
        assert not gen_matrix.is_source_built(helper, "plain")
    entries = gen_matrix.generate(None)["include"]
    assert any(entry["source_built"] for entry in entries)
    assert not any(entry["source_built"] for entry in entries if entry["track"] == "patched")


def check_published_gap_selection() -> None:
    # `--published` rebuilds an identity the catalog does not carry yet, so a
    # version-authority change cannot wait for an unrelated image push.
    with TemporaryDirectory() as temporary_directory:
        root = Path(temporary_directory)
        write_image(root / "images/trivy", name="trivy", versions="0.73.0", package_version="0.74.0")
        catalog = root / "catalog.json"
        catalog.write_text(json.dumps({"images": [{"name": "trivy", "version": "0.73.0"}]}), encoding="utf-8")
        with (
            patch.object(gen_matrix, "ROOT", root),
            patch.object(gen_matrix, "changed_paths", return_value=set()),
        ):
            assert gen_matrix.generate("base")["include"] == []
            entries = gen_matrix.generate("base", published_catalog=catalog)["include"]
            assert [(entry["name"], entry["tag_version"]) for entry in entries] == [("trivy", "0.74.0")]
            catalog.write_text(json.dumps({"images": [{"name": "trivy", "version": "0.74.0"}]}), encoding="utf-8")
            assert gen_matrix.generate("base", published_catalog=catalog)["include"] == []


def check_published_input_digest_pruning() -> None:
    # A changed image whose published record already carries the candidate input
    # digest was built by a trusted main run, so the delta must not rebuild it.
    with TemporaryDirectory() as temporary_directory:
        root = Path(temporary_directory)
        write_image(root / "images/trivy", name="trivy", versions="0.73.0")
        catalog = root / "catalog.json"
        with (
            patch.object(gen_matrix, "ROOT", root),
            patch.object(gen_matrix, "changed_paths", return_value={"images/trivy/apko.yaml"}),
        ):
            fingerprint = gen_matrix.input_digest(root / "images/trivy", "plain")
            stale = {"name": "trivy", "version": "0.73.0", "inputDigest": f"sha256:{'0' * 64}"}
            catalog.write_text(json.dumps({"images": [stale]}), encoding="utf-8")
            assert len(gen_matrix.generate("base", published_catalog=catalog)["include"]) == 1
            catalog.write_text(json.dumps({"images": [{"name": "trivy", "version": "0.73.0"}]}), encoding="utf-8")
            assert len(gen_matrix.generate("base", published_catalog=catalog)["include"]) == 1
            current = {**stale, "inputDigest": fingerprint}
            catalog.write_text(json.dumps({"images": [current]}), encoding="utf-8")
            assert gen_matrix.generate("base", published_catalog=catalog)["include"] == []
            assert len(gen_matrix.generate("base")["include"]) == 1
            target = gen_matrix.generate(None, published_catalog=catalog, remediation_target="trivy@0.73.0")
            assert len(target["include"]) == 1

        # scan_identity.py is not hashed into the input digest, so its sample must
        # still build when the published record matches.
        write_image(root / "images/rqlite", name="rqlite", versions="1", package_version="1.0.0")
        with (
            patch.object(gen_matrix, "ROOT", root),
            patch.object(gen_matrix, "changed_paths", return_value={"scripts/scan_identity.py"}),
        ):
            rqlite = {
                "name": "rqlite",
                "version": "1",
                "inputDigest": gen_matrix.input_digest(root / "images/rqlite", "plain"),
            }
            catalog.write_text(json.dumps({"images": [current, rqlite]}), encoding="utf-8")
            entries = gen_matrix.generate("base", published_catalog=catalog)["include"]
            assert [entry["context"] for entry in entries] == [gen_matrix.SCAN_IDENTITY_SAMPLE]


def check_apk_repository_consumers() -> None:
    with TemporaryDirectory() as temporary_directory:
        root = Path(temporary_directory)
        consumer = root / "images/consumer"
        other = root / "images/other"
        write_image(consumer, name="consumer", versions="1", package_version="1.0.0")
        write_image(other, name="other", versions="1", package_version="1.0.0")
        consumer_config = consumer / "apko.yaml"
        consumer_config.write_text(
            "contents:\n  repositories:\n"
            f"    - {gen_matrix.APK_REPOSITORY_URL}\n"
            "  packages:\n    - consumer@local\n",
            encoding="utf-8",
        )
        for relative in gen_matrix.APK_REPOSITORY_PATHS:
            path = root / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(f"{relative}: before\n", encoding="utf-8")

        with patch.object(gen_matrix, "ROOT", root):
            consumer_digest = gen_matrix.input_digest(consumer, "plain")
            other_digest = gen_matrix.input_digest(other, "plain")
            state = root / "packages/repository-state.json"
            state.write_text("repository-state: after\n", encoding="utf-8")
            assert consumer_digest != gen_matrix.input_digest(consumer, "plain")
            assert other_digest == gen_matrix.input_digest(other, "plain")
            with patch.object(
                gen_matrix,
                "changed_paths",
                return_value={"packages/repository-state.json"},
            ):
                entries = gen_matrix.generate("base")["include"]
        assert [(entry["name"], entry["context"]) for entry in entries] == [
            ("consumer", "images/consumer")
        ]


def check_scan_identity_selection() -> None:
    # A declared scan-identity changes the attested SBOM, so a metadata-only edit that
    # declares one must build and re-fingerprint; other metadata edits stay catalog-only.
    with TemporaryDirectory() as temporary_directory:
        root = Path(temporary_directory)
        for name in ("tool", "rqlite"):
            write_image(root / f"images/{name}", name=name, versions="1", package_version="1.0.0")
        metadata = root / "images/tool/metadata.yaml"

        def selected(*paths: str) -> list[str]:
            with patch.object(gen_matrix, "changed_paths", return_value=set(paths)):
                return sorted(entry["context"] for entry in gen_matrix.generate("base")["include"])

        with patch.object(gen_matrix, "ROOT", root):
            before = gen_matrix.input_digest(root / "images/tool", "plain")
            rqlite = gen_matrix.input_digest(root / "images/rqlite", "plain")
            metadata.write_text(metadata.read_text(encoding="utf-8") + "category: Tools\n", encoding="utf-8")
            assert selected("images/tool/metadata.yaml") == []
            assert gen_matrix.input_digest(root / "images/tool", "plain") == before

            metadata.write_text(
                metadata.read_text(encoding="utf-8") + "scan-identity: [cpe:2.3:a:example:tool]\n", encoding="utf-8"
            )
            assert selected("images/tool/metadata.yaml") == ["images/tool"]
            declared = gen_matrix.input_digest(root / "images/tool", "plain")
            assert declared != before
            metadata.write_text(
                metadata.read_text(encoding="utf-8").replace("example:tool", "example:other"), encoding="utf-8"
            )
            assert gen_matrix.input_digest(root / "images/tool", "plain") != declared

            # A change to the rule validates one real melange build, not every image.
            assert selected("scripts/scan_identity.py") == [gen_matrix.SCAN_IDENTITY_SAMPLE]

            tool = gen_matrix.input_digest(root / "images/tool", "plain")
            # A pure APKO image opts in with scan-package; until one does, a rule change builds rqlite only.
            apko = root / "images/apkotool"
            write_image(apko, name="apkotool", versions="1")
            (apko / "apko.lock.json").write_text(apko_lock(apkotool="1.4.2-r3", busybox="1.37.0-r5"), encoding="utf-8")
            assert selected("scripts/trim_sbom.py") == [gen_matrix.SCAN_IDENTITY_SAMPLE]
            plain = gen_matrix.input_digest(apko, "plain")
            apko_metadata = apko / "metadata.yaml"
            apko_metadata.write_text(
                apko_metadata.read_text(encoding="utf-8")
                + "scan-identity: [cpe:2.3:a:example:apkotool]\nscan-package: apkotool\n",
                encoding="utf-8",
            )
            assert selected("images/apkotool/metadata.yaml") == ["images/apkotool"]
            opted = gen_matrix.input_digest(apko, "plain")
            assert opted != plain
            apko_metadata.write_text(
                apko_metadata.read_text(encoding="utf-8").replace("scan-package: apkotool", "scan-package: busybox"),
                encoding="utf-8",
            )
            assert gen_matrix.input_digest(apko, "plain") not in {plain, opted}
            for path in gen_matrix.SCAN_IDENTITY_PATHS:
                assert selected(path) == ["images/apkotool", gen_matrix.SCAN_IDENTITY_SAMPLE], path
            # Opting in is image-local: the other images keep their fingerprints.
            assert gen_matrix.input_digest(root / "images/tool", "plain") == tool
            assert gen_matrix.input_digest(root / "images/rqlite", "plain") == rqlite


def check_authority_drift() -> None:
    # Source-built metadata temporarily records channel granularity while
    # melange owns the version. A Renovate bump can therefore add drift until
    # the image-local metadata migration lands; that is expected, not a
    # repository-wide fixed set.
    declared = re.compile(r"^versions:\s*\[\s*([^,\]\s]+)\s*\]\s*$", re.MULTILINE)
    drifted = set()
    for directory in gen_matrix.image_directories():
        metadata = directory / "metadata.yaml"
        parsed = gen_matrix.parse_metadata(metadata)
        match = declared.search(metadata.read_text(encoding="utf-8"))
        # A patched image already derived its version from source.yaml before this
        # change, so only wolfi metadata can drift from a new authority here.
        if parsed.track == "wolfi" and match is not None and match.group(1) != parsed.versions[0]:
            drifted.add(
                (
                    directory.relative_to(gen_matrix.ROOT).as_posix(),
                    match.group(1),
                    parsed.versions[0],
                    parsed.enabled,
                )
            )
    # A catalog containing the old metadata-authoritative identities must make
    # the published-gap selector choose every enabled correction, including
    # drift introduced by the pull request currently running this test.
    old_by_context = {
        context: old
        for context, old, _, enabled in drifted
        if enabled
    }
    full = gen_matrix.generate(None)["include"]
    previous = {
        "images": [
            {
                "name": entry["name"],
                "version": (
                    entry["tag_version"]
                    if entry["context"] not in old_by_context
                    else old_by_context[entry["context"]]
                    if entry["flavor"] == "plain"
                    else f"{old_by_context[entry['context']]}-{entry['flavor']}"
                ),
            }
            for entry in full
        ]
    }
    with TemporaryDirectory() as temporary_directory:
        catalog = Path(temporary_directory) / "catalog.json"
        catalog.write_text(json.dumps(previous), encoding="utf-8")
        with patch.object(gen_matrix, "changed_paths", return_value=set()):
            gaps = gen_matrix.generate("base", published_catalog=catalog)["include"]
    assert {(entry["name"], entry["tag_version"]) for entry in gaps} == {
        (entry["name"], entry["tag_version"])
        for entry in full
        if entry["context"] in old_by_context
    }


def check_replaced_push_run_is_recovered() -> None:
    # Two merges land while a main run executes. GitHub replaces the first pending push
    # run, so only the second runs, and its event.before is the first merge. The trusted
    # base (the last successful main push run) must still select the first merge's image.
    with TemporaryDirectory() as temporary_directory:
        root = Path(temporary_directory) / "repo"
        for name in ("built", "first", "second"):
            write_image(root / f"images/{name}", name=name, versions="1", package_version="1.0.0")

        def git(*arguments: str) -> str:
            return subprocess.run(
                ["git", "-c", "user.email=test@example.com", "-c", "user.name=test", *arguments],
                cwd=root,
                check=True,
                capture_output=True,
                text=True,
            ).stdout.strip()

        git("init", "--quiet", "--initial-branch=main")
        git("add", ".")
        git("commit", "--quiet", "-m", "built and published")
        built = git("rev-parse", "HEAD")
        for name in ("first", "second"):
            (root / f"images/{name}/apko.yaml").write_text("contents:\n  packages:\n    - curl\n", encoding="utf-8")
            git("add", ".")
            git("commit", "--quiet", "-m", f"merge {name}")
        before = git("rev-parse", "HEAD~1")

        def run(head_sha: str, conclusion: str, created_at: str) -> dict[str, object]:
            return {
                "event": "push",
                "head_branch": "main",
                "status": "completed",
                "conclusion": conclusion,
                "head_repository": {"full_name": "owner/repo"},
                "head_sha": head_sha,
                "created_at": created_at,
                "html_url": f"https://github.com/owner/repo/actions/runs/{created_at}",
            }

        # The first merge's run was cancelled while pending, so it is absent or not successful.
        # A forged run for an unrelated commit and another repository's run are never trusted.
        orphan = git("commit-tree", "-m", "orphan", git("hash-object", "-t", "tree", "/dev/null"))
        runs = {
            "workflow_runs": [
                run(orphan, "success", "2026-11-09T03:00:00Z"),
                {**run(before, "success", "2026-11-09T02:00:00Z"), "head_repository": {"full_name": "fork/repo"}},
                run(before, "cancelled", "2026-11-09T01:30:00Z"),
                run(built, "success", "2026-11-09T01:00:00Z"),
            ]
        }
        bin_directory = Path(temporary_directory) / "bin"
        bin_directory.mkdir()
        runs_file = Path(temporary_directory) / "runs.json"
        runs_file.write_text(json.dumps(runs), encoding="utf-8")
        gh = bin_directory / "gh"
        gh.write_text(f"#!/bin/sh\ncat '{runs_file}'\n", encoding="utf-8")
        gh.chmod(0o755)
        environment = {**os.environ, "PATH": f"{bin_directory}:{os.environ['PATH']}", "REPOSITORY": "owner/repo"}
        script = gen_matrix.ROOT / "scripts/trusted_build_base.sh"
        base = subprocess.run(
            [str(script), "HEAD"], cwd=root, env=environment, check=True, capture_output=True, text=True
        ).stdout.strip()
        assert base == built, base

        with patch.object(gen_matrix, "ROOT", root):
            stranded = gen_matrix.generate(before)["include"]
            recovered = gen_matrix.generate(base)["include"]
        assert [entry["name"] for entry in stranded] == ["second"]
        assert [entry["name"] for entry in recovered] == ["first", "second"]

        # With no trusted successful run the helper fails instead of guessing a base.
        runs_file.write_text(json.dumps({"workflow_runs": runs["workflow_runs"][:3]}), encoding="utf-8")
        failed = subprocess.run([str(script), "HEAD"], cwd=root, env=environment, capture_output=True, text=True)
        assert failed.returncode != 0 and failed.stdout == ""


def main() -> None:
    with TemporaryDirectory() as temporary_directory:
        root = Path(temporary_directory)
        source = root / "source.yaml"
        accepted = {registry for registry in REGISTRIES if source_is_valid(source, registry)}
        assert accepted == set(REGISTRIES), accepted
        assert all(not source_is_valid(source, registry) for registry in REJECTED_REGISTRIES)

        for tag, expected in (
            ("10.0.65", "10.0.65"),
            ("v10.0.65", "10.0.65"),
            ("12-slim", "12"),
            ("12.3-ubi10", "12.3"),
        ):
            assert gen_matrix.source_version(f"docker.io/example/image:{tag}", source) == expected
        try:
            gen_matrix.source_version("docker.io/example/image:latest", source)
        except gen_matrix.MetadataError:
            pass
        else:
            raise AssertionError("non-version source tag was accepted")

        patched = root / "patched"
        patched.mkdir()
        (patched / "source.yaml").write_text(
            "image: docker.io/example/image:12.3-ubi10\n"
            f"digest: sha256:{'0' * 64}\n"
            "platforms: [linux/amd64, linux/arm64]\n",
            encoding="utf-8",
        )
        metadata = patched / "metadata.yaml"
        metadata.write_text(
            "name: example\ntrack: patched\ndescription: Example.\nenabled: true\n",
            encoding="utf-8",
        )
        (patched / "source.yaml").unlink()
        try:
            gen_matrix.parse_metadata(metadata)
        except gen_matrix.MetadataError as error:
            assert str(error).endswith("missing source.yaml")
        else:
            raise AssertionError("missing patched source was accepted")
        (patched / "source.yaml").write_text(
            "image: docker.io/example/image:12.3-ubi10\n"
            f"digest: sha256:{'0' * 64}\n"
            "platforms: [linux/amd64, linux/arm64]\n",
            encoding="utf-8",
        )
        parsed = gen_matrix.parse_metadata(metadata)
        assert parsed.upstream == "docker.io/example/image:12.3-ubi10"
        assert parsed.versions == ("12.3",)
        metadata.write_text(
            "name: example\ntrack: patched\ndescription: Example.\n"
            "upstream: docker.io/example/stale:1\nversions: [1]\nenabled: true\n",
            encoding="utf-8",
        )
        parsed = gen_matrix.parse_metadata(metadata)
        assert parsed.upstream == "docker.io/example/image:12.3-ubi10"
        assert parsed.versions == ("12.3",)
        metadata.write_text(
            "name: example\ntrack: patched\ndescription: Example 1.2.3.\n"
            "enabled: true\n",
            encoding="utf-8",
        )
        try:
            gen_matrix.parse_metadata(metadata)
        except gen_matrix.MetadataError as error:
            assert str(error).endswith("description must not contain a version")
        else:
            raise AssertionError("version-bearing metadata description was accepted")
        metadata.write_text(
            "name: example\ntrack: patched\ndescription: S3-compatible example.\n"
            "enabled: true\n",
            encoding="utf-8",
        )


        with patch.object(
            gen_matrix,
            "changed_paths",
            return_value={"images/trivy/metadata.yaml"},
        ):
            assert gen_matrix.generate("base")["include"] == []
        with patch.object(
            gen_matrix,
            "changed_paths",
            return_value={"images/trivy/tests/test.sh"},
        ):
            assert gen_matrix.generate("base")["include"] == []
        with patch.object(
            gen_matrix,
            "changed_paths",
            return_value={"images/trivy/tests/fixture.json"},
        ):
            assert gen_matrix.generate("base")["include"] == []
        with patch.object(
            gen_matrix,
            "changed_paths",
            return_value={"images/trivy/apko.yaml"},
        ):
            changed = gen_matrix.generate("base")["include"]
        assert len(changed) == 1
        assert changed[0]["context"] == "images/trivy"

        static = gen_matrix.ROOT / "images/static"
        static_copy = root / "images/static"
        copytree(static, static_copy)
        with patch.object(gen_matrix, "ROOT", root):
            fingerprint = gen_matrix.input_digest(static_copy, "plain")
            for ignored in (static_copy / "metadata.yaml", static_copy / "tests/test.sh"):
                ignored.write_bytes(ignored.read_bytes() + b"\n")
                assert fingerprint == gen_matrix.input_digest(static_copy, "plain")
            apko = static_copy / "apko.yaml"
            apko.write_bytes(apko.read_bytes() + b"\n")
            assert fingerprint != gen_matrix.input_digest(static_copy, "plain")
        assert fingerprint.startswith("sha256:") and len(fingerprint) == 71
        fingerprint = gen_matrix.input_digest(static, "plain")

        catalog = root / "catalog.json"
        catalog.write_text(
            json.dumps(
                {
                    "images": [
                        {
                            "name": "static",
                            "version": gen_matrix.parse_metadata(static / "metadata.yaml").versions[0],
                            "inputDigest": fingerprint,
                            "validatedAt": datetime.now(UTC).isoformat().replace("+00:00", "Z"),
                        }
                    ]
                }
            ),
            encoding="utf-8",
        )
        cached = gen_matrix.cached_images(catalog, timedelta(hours=24))
        static_version = gen_matrix.parse_metadata(static / "metadata.yaml").versions[0]
        assert cached[("static", static_version)] == fingerprint
        assert not any(entry["context"] == "images/static" for entry in gen_matrix.generate(None, catalog)["include"])
        remediated = gen_matrix.generate(
            None,
            catalog,
            remediation_target=f"static@{static_version}",
        )["include"]
        assert len(remediated) == 1
        assert remediated[0]["context"] == "images/static"
        assert remediated[0]["tag_version"] == static_version

        caddy = gen_matrix.parse_metadata(gen_matrix.ROOT / "images/caddy/metadata.yaml")
        fips = gen_matrix.generate(
            None,
            remediation_target=f"{caddy.name}@{caddy.versions[0]}-fips",
        )["include"]
        assert len(fips) == 1
        assert fips[0]["context"] == "images/caddy"
        assert fips[0]["flavor"] == "fips"

        try:
            gen_matrix.generate(None, remediation_target="missing@1")
        except gen_matrix.MetadataError as error:
            assert "must identify exactly one enabled image stream" in str(error)
        else:
            raise AssertionError("missing remediation target was accepted")
        document = json.loads(catalog.read_text(encoding="utf-8"))
        document["images"][0]["validatedAt"] = (datetime.now(UTC) - timedelta(hours=25)).isoformat()
        catalog.write_text(json.dumps(document), encoding="utf-8")
        assert gen_matrix.cached_images(catalog, timedelta(hours=24)) == {}

        document["images"][0]["validatedAt"] = datetime.now().isoformat()
        catalog.write_text(json.dumps(document), encoding="utf-8")
        assert gen_matrix.cached_images(catalog, timedelta(hours=24)) == {}

    check_version_derivation()
    check_source_bump_matrix()
    check_major_tag()
    check_publish_targets()
    check_flavor_only_melange()
    check_source_built_flag()
    check_published_gap_selection()
    check_published_input_digest_pruning()
    check_authority_drift()
    check_apk_repository_consumers()
    check_scan_identity_selection()
    check_replaced_push_run_is_recovered()


if __name__ == "__main__":
    main()
