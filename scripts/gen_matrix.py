#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.13"
# dependencies = []
# ///
# How to run:
#   uv run scripts/gen_matrix.py --all
#   uv run scripts/gen_matrix.py --changed origin/main

from __future__ import annotations

import hashlib
import json
import re
import subprocess
import sys
from datetime import UTC, datetime, timedelta
from dataclasses import dataclass
from pathlib import Path
from typing import Final, Literal, TypedDict

ROOT: Final = Path(__file__).resolve().parents[1]
GLOBAL_PATHS: Final = {
    ".github/actions/publish-image/action.yaml",
    ".github/workflows/build.yaml",
    ".github/workflows/publish.yaml",
    "scripts/replace_gosu.sh",
    "scripts/evaluate_scan_gate.sh",
    "pipelines/go/untagged-release-modules.json",
    "scripts/untagged_go_modules.py",
    "scripts/parse_push_digest.sh",
    "scripts/install_image_tools.sh",
    "scripts/runner_environment.sh",
}
GO_REMEDIATE_PATHS: Final = {
    "pipelines/go/remediate.yaml",
    "pipelines/go/untagged-release-modules.json",
    "scripts/build_candidate.sh",
}
COREPACK_INSTALL_PATHS: Final = {"pipelines/corepack/install.yaml", "scripts/build_candidate.sh"}
CARGO_REMEDIATE_PATHS: Final = {"pipelines/cargo/remediate.yaml", "scripts/build_candidate.sh"}
COREPACK_INSTALL_SAMPLE: Final = "images/argocd"
GO_REMEDIATE_SAMPLE: Final = "images/rqlite"
SCAN_IDENTITY_PATHS: Final = {"scripts/scan_identity.py", "scripts/trim_sbom.py"}
SCAN_IDENTITY_SAMPLE: Final = "images/rqlite"
FINGERPRINT_VERSION: Final = "verity-image-receipt-v1"
APK_REPOSITORY_URL: Final = "https://tektum.github.io/verity-images/apk"
APK_REPOSITORY_PATHS: Final = {
    "packages/keys/verity-apk-2026.rsa.pub",
    "packages/repository-state.json",
    "packages/repository-state.pin.json",
    "packages/repository-state.schema.json",
}
IMAGE_OWNER: Final = "tektum"
# Images published under a name other than their directory. Everything else must match it, so a
# metadata edit cannot redirect a build to another image's repository and `latest` tag.
IMAGE_NAME_EXCEPTIONS: Final = {
    "images/postgres/17": "postgres-17-trixie",
    "images/postgres/18": "postgres-18-trixie",
    "patched/emqx-5": "emqx",
    "patched/rabbitmq-4": "rabbitmq",
}
SOURCE_REGISTRIES: Final = frozenset({"docker.io", "registry.k8s.io", "docker.elastic.co", "ghcr.io"})
COMMON_REQUIRED_FIELDS: Final = {"name", "track", "description", "enabled"}
WOLFI_REQUIRED_FIELDS: Final = {"upstream", "versions"}
DESCRIPTION_VERSION: Final = re.compile(r"(?<![A-Za-z0-9])v?\d+(?:\.\d+)*(?![A-Za-z0-9])")
NUMERIC_VERSION: Final = re.compile(r"\d+(?:\.\d+)*")
# NVD spells a few products with a slash (erlang:erlang/otp); scan_identity.py escapes it in the CPE.
SCAN_IDENTITY_CPE: Final = re.compile(
    r"cpe:2\.3:a:([a-z0-9][a-z0-9_.-]*):([a-z0-9][a-z0-9_.-]*(?:/[a-z0-9][a-z0-9_.-]*)*)"
)
SCAN_IDENTITY_PURL: Final = re.compile(r"pkg:[a-z][a-z0-9.+-]*/[^@?#\s]+")

# An optional `@vars.<name>` suffix versions one scan identity from that melange var instead of the recipe
# version (a bundled component, e.g. emissary's Envoy). The var keeps its own `# renovate:` annotation, so
# an upstream bump moves the scanned version with no second version string to keep in sync.
SCAN_IDENTITY_VERSION_VAR: Final = re.compile(r"[A-Za-z0-9_-]+")


def split_scan_identity(entry: str) -> tuple[str, str | None]:
    """(bare identity, version var or None) for one metadata scan-identity entry."""
    identity, at, ref = entry.rpartition("@vars.")
    if not at:
        return entry, None
    return identity, ref

# A Wolfi package name, and an APK version whose upstream part versions a pure APKO scan identity:
# the `-rN` build epoch is dropped, and so is a `_gitYYYYMMDD` snapshot suffix, which leaves the
# release the snapshot was cut after. Any other APK suffix (_p1, _rc1, ...) has no reliable
# upstream spelling, so it fails closed instead of guessing.
SCAN_PACKAGE: Final = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+-]*")
APK_UPSTREAM_VERSION: Final = re.compile(r"([0-9][0-9A-Za-z.]*?)(?:_git[0-9]+)?-r[0-9]+")
INLINE_COMMENT: Final = re.compile(r"\s+#.*$")
IMAGE_ROOTS: Final = frozenset({"images", "patched"})

type Track = Literal["wolfi", "patched"]
GLOBAL_SAMPLES: Final[dict[tuple[Track, str], str]] = {
    ("wolfi", "plain"): "images/static",
    ("wolfi", "fips"): "images/go/1.26",
    ("patched", "plain"): "patched/debian-12-slim",
}


class MatrixEntry(TypedDict):
    name: str
    build_name: str
    flavor: str
    track: Track
    context: str
    platforms: str
    description: str
    upstream: str
    version: str
    tag_version: str
    major: str
    latest: bool
    owner: str
    evidence_file: str
    source_built: bool
    input_digest: str


class Matrix(TypedDict):
    include: list[MatrixEntry]


@dataclass(frozen=True, slots=True)
class Metadata:
    name: str
    track: Track
    description: str
    upstream: str
    versions: tuple[str, ...]
    flavors: tuple[str, ...]
    major: str
    owner: str
    enabled: bool
    category: str
    scan_identity: tuple[str, ...]              # raw entries; keep the @vars. suffix for the input digest
    scan_identity_vars: tuple[str | None, ...]  # per entry: version var from a @vars.<name> suffix, or None
    scan_package: str


class MetadataError(ValueError):
    ...


@dataclass(frozen=True, slots=True)
class Source:
    image: str
    digest: str
    platforms: tuple[str, ...]


def parse_scalar(raw: str) -> str | bool | tuple[str, ...]:
    value = raw.strip()
    if value in {"true", "false"}:
        return value == "true"
    if value.startswith("[") and value.endswith("]"):
        return tuple(item.strip().strip('"\'') for item in value[1:-1].split(",") if item.strip())
    return value.strip('"\'')


def parse_metadata(path: Path) -> Metadata:
    values: dict[str, str | bool | tuple[str, ...]] = {}
    for line_number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        key, separator, raw = stripped.partition(":")
        if not separator or not key or key in values:
            raise MetadataError(f"{path}:{line_number}: invalid metadata entry")
        values[key] = parse_scalar(raw)

    match values.get("track"):
        case "wolfi":
            track: Track = "wolfi"
            required = COMMON_REQUIRED_FIELDS | WOLFI_REQUIRED_FIELDS
        case "patched":
            track = "patched"
            required = COMMON_REQUIRED_FIELDS
        case _:
            raise MetadataError(f"{path}: track must be wolfi or patched")
    optional = {"flavors", "major", "owner", "category", "scan-identity", "scan-package"}
    allowed = required | optional | (WOLFI_REQUIRED_FIELDS if track == "patched" else set())
    missing = required - values.keys()
    unknown = values.keys() - allowed
    if missing or unknown:
        raise MetadataError(f"{path}: missing={sorted(missing)} unknown={sorted(unknown)}")

    if track == "patched":
        source_path = path.parent / "source.yaml"
        if not source_path.is_file():
            raise MetadataError(f"{path.parent}: missing source.yaml")
        source = parse_source(source_path)
        upstream = source.image
        versions = (source_version(source.image, source_path),)
    else:
        upstream = values["upstream"]
        versions = values["versions"]
        if not isinstance(upstream, str):
            raise MetadataError(f"{path}: upstream must be a string")
        if not isinstance(versions, tuple) or len(versions) != 1 or not str(versions[0]).strip():
            raise MetadataError(f"{path}: versions must contain exactly one non-empty version")
        published = melange_version(path.parent)
        if published is not None:
            versions = (channel_version(str(versions[0]), published, path),)
    version = str(versions[0])
    stream = stream_directory(path)
    if stream is not None and version != stream and not version.startswith(f"{stream}."):
        raise MetadataError(f"{path}: version {version} must stay inside the {stream} stream directory")
    enabled = values["enabled"]
    if not isinstance(enabled, bool):
        raise MetadataError(f"{path}: enabled must be true or false")
    description = str(values["description"])
    if DESCRIPTION_VERSION.search(description):
        raise MetadataError(f"{path}: description must not contain a version")
    flavors = values.get("flavors", ("plain",))
    if not isinstance(flavors, tuple) or not flavors or len(flavors) != len(set(flavors)):
        raise MetadataError(f"{path}: flavors must be a non-empty unique list")
    major = values.get("major", "")
    if not isinstance(major, str):
        raise MetadataError(f"{path}: major must be a string")
    if major and major != version.split(".")[0]:
        raise MetadataError(
            f"{path}: major {major} must be the major component of the published version {version}"
        )
    scan_identity = values.get("scan-identity", ())
    scan_package = values.get("scan-package", "")
    identity_parts = tuple(split_scan_identity(entry) for entry in scan_identity) if isinstance(scan_identity, tuple) else ()
    is_melange = (path.parent / "melange.yaml").is_file()
    if "scan-identity" in values:
        if (
            not isinstance(scan_identity, tuple)
            or not scan_identity
            or len(set(identity for identity, _ in identity_parts)) != len(scan_identity)
            or not all(
                (SCAN_IDENTITY_CPE.fullmatch(i) or SCAN_IDENTITY_PURL.fullmatch(i))
                and (var is None or SCAN_IDENTITY_VERSION_VAR.fullmatch(var))
                for i, var in identity_parts
            )
        ):
            raise MetadataError(
                f"{path}: scan-identity must be a unique list of cpe:2.3:a:VENDOR:PRODUCT or pkg:TYPE/NAME "
                "entries without a version; an optional @vars.<name> suffix versions one entry from that melange var"
            )
        if is_melange:
            if "scan-package" in values:
                raise MetadataError(f"{path}: scan-package is for pure APKO images; melange.yaml versions the identity")
        elif track == "wolfi" and is_pure_apko(path.parent):
            if any(var is not None for _, var in identity_parts):
                raise MetadataError(
                    f"{path}: @vars.<name> is for melange recipes; a pure APKO identity is versioned by scan-package"
                )
            if not isinstance(scan_package, str) or not SCAN_PACKAGE.fullmatch(scan_package):
                raise MetadataError(
                    f"{path}: scan-identity on a pure APKO image requires scan-package, the Wolfi package "
                    "whose locked version versions the identity"
                )
            check_scan_package(path, scan_package)
        else:
            raise MetadataError(
                f"{path}: scan-identity requires an image-local melange.yaml, or a pure APKO image with scan-package"
            )
    elif "scan-package" in values:
        raise MetadataError(f"{path}: scan-package is only valid with scan-identity")

    return Metadata(
        name=str(values["name"]),
        track=track,
        description=description,
        upstream=upstream,
        versions=versions,
        flavors=flavors,
        major=major,
        owner=str(values.get("owner", "tektum")),
        enabled=enabled,
        category=str(values.get("category", "")),
        scan_identity=scan_identity,
        scan_identity_vars=tuple(var for _, var in identity_parts),
        scan_package=str(scan_package),
    )


def parse_source(path: Path) -> Source:
    values: dict[str, str | bool | tuple[str, ...]] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        key, separator, raw = line.partition(":")
        if separator:
            values[key.strip()] = parse_scalar(raw)
    image = values.get("image")
    digest = values.get("digest")
    platforms = values.get("platforms")
    if not isinstance(image, str) or not any(
        image.startswith(f"{registry}/") for registry in SOURCE_REGISTRIES
    ):
        raise MetadataError(f"{path}: image must use an approved fully qualified registry")
    if not isinstance(digest, str) or not digest.startswith("sha256:") or len(digest) != 71:
        raise MetadataError(f"{path}: digest must be a pinned sha256")
    if not isinstance(platforms, tuple) or platforms != ("linux/amd64", "linux/arm64"):
        raise MetadataError(f"{path}: platforms must be [linux/amd64, linux/arm64]")
    return Source(image=image, digest=digest, platforms=platforms)


def source_version(image: str, path: Path) -> str:
    tag = image.rsplit(":", 1)[-1]
    match = re.fullmatch(r"v?(\d+(?:\.\d+)*)(?:-.*)?", tag)
    if match is None:
        raise MetadataError(f"{path}: image tag must start with a numeric version")
    return match.group(1)


def block_scalar(contents: str, block: str, field: str) -> str | None:
    pattern = re.compile(rf"^\s{{2,}}{re.escape(field)}:\s*(\S.*?)\s*$")
    inside = False
    for line in contents.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if line.rstrip() == f"{block}:":
            inside = True
            continue
        if inside:
            if not line[0].isspace():
                break
            if (match := pattern.match(line)) is not None:
                return INLINE_COMMENT.sub("", match.group(1)).strip("\"'")
    return None


def melange_version(directory: Path) -> str | None:
    """Upstream version a source-built image publishes, or None when metadata owns it."""
    path = directory / "melange.yaml"
    if not path.is_file():
        return None
    contents = path.read_text(encoding="utf-8")
    if block_scalar(contents, "vars", "upstream-version") is not None:
        return None
    version = block_scalar(contents, "package", "version")
    if version is None:
        raise MetadataError(f"{path}: package.version is missing")
    return version


def is_pure_apko(directory: Path) -> bool:
    """An image assembled from repository packages only: an apko.yaml and no melange recipe of any flavor."""
    return (directory / "apko.yaml").is_file() and not any(directory.glob("*melange.yaml"))


def apk_upstream_version(version: str) -> str | None:
    """The upstream release in an APK version (see APK_UPSTREAM_VERSION), or None when it has no safe spelling."""
    match = APK_UPSTREAM_VERSION.fullmatch(version)
    return match.group(1) if match else None


def lock_entries(lock: Path) -> list[tuple[str, str, str]]:
    """(name, architecture, APK version) of every package an apko lock installs."""
    try:
        entries = json.loads(lock.read_text(encoding="utf-8"))["contents"]["packages"]
        return [(str(entry["name"]), str(entry["architecture"]), str(entry["version"])) for entry in entries]
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise MetadataError(f"{lock}: unreadable apko lock: {error!r}") from error


def locked_versions(lock: Path, package: str) -> dict[str, str]:
    """Architecture -> APK version of one package in an apko lock."""
    return {architecture: version for name, architecture, version in lock_entries(lock) if name == package}


def check_scan_package(path: Path, package: str) -> None:
    """Every committed lock installs the scan package on each of its architectures, at a scannable version."""
    locks = sorted(path.parent.glob("*apko.lock.json"))
    if not locks:
        raise MetadataError(f"{path}: scan-package {package} needs a committed apko.lock.json")
    for lock in locks:
        versions = locked_versions(lock, package)
        if missing := sorted({architecture for _, architecture, _ in lock_entries(lock)} - versions.keys()):
            raise MetadataError(f"{path}: scan-package {package} is not installed by {lock.name} for {', '.join(missing)}")
        for architecture, version in sorted(versions.items()):
            if apk_upstream_version(version) is None:
                raise MetadataError(
                    f"{path}: {lock.name} locks {package} {version} ({architecture}); only N-rN and N_gitDATE-rN "
                    "APK versions have an upstream version to scan"
                )


def channel_version(declared: str, source: str, path: Path) -> str:
    if not declared[:1].isdecimal():
        return declared
    if not NUMERIC_VERSION.fullmatch(declared):
        raise MetadataError(f"{path}: versions must be a numeric channel or a literal channel")
    if not NUMERIC_VERSION.fullmatch(source):
        raise MetadataError(
            f"{path}: melange package.version {source} is not upstream version syntax; "
            "declare vars.upstream-version to keep an explicit metadata version"
        )
    return ".".join(source.split(".")[: len(declared.split("."))])


def stream_directory(path: Path) -> str | None:
    parents = path.parents
    return path.parent.name if len(parents) > 2 and parents[2].name in IMAGE_ROOTS else None


def changed_paths(base_ref: str) -> set[str]:
    result = subprocess.run(
        ["git", "diff", "--name-only", f"{base_ref}...HEAD"],
        cwd=ROOT,
        check=True,
        capture_output=True,
        text=True,
    )
    return set(result.stdout.splitlines())


def declares_scan_identity(path: str) -> bool:
    """A metadata edit that declares scan-identity changes the attested SBOM, so it must build."""
    return (ROOT / path).is_file() and bool(parse_metadata(ROOT / path).scan_identity)

def is_validation_path(path: str) -> bool:
    return "/tests/" in f"/{path}"



def image_directories() -> list[Path]:
    return sorted(path.parent for root in ("images", "patched") for path in (ROOT / root).glob("**/metadata.yaml"))


def check_publish_targets(catalog: list[tuple[Path, Metadata]], latest: dict[str, str]) -> None:
    """Bind every GHCR repository to one image directory, and every tag in it to one image."""
    claims: dict[str, str] = {}
    targets: dict[tuple[str, str], str] = {}
    for directory, metadata in catalog:
        relative = directory.relative_to(ROOT).as_posix()
        root, image = relative.split("/")[:2]
        expected = IMAGE_NAME_EXCEPTIONS.get(relative, image)
        if metadata.name != expected:
            raise MetadataError(f"{relative}: name must be {expected}, not {metadata.name}")
        if metadata.owner != IMAGE_OWNER:
            raise MetadataError(f"{relative}: owner must be {IMAGE_OWNER}, not {metadata.owner}")
        claim = claims.setdefault(metadata.name, f"{root}/{image}")
        if claim != f"{root}/{image}":
            raise MetadataError(f"{relative}: name {metadata.name} already belongs to {claim}")
        if not metadata.enabled:
            continue
        # The tags the publish-image action moves for this image.
        version = metadata.versions[0]
        tags = [version]
        if version == latest[metadata.name]:
            tags.append("latest")
            if metadata.major:
                tags.append(version.split(".")[0])
        for flavor in metadata.flavors:
            for base in tags:
                tag = base if flavor == "plain" else f"{base}-{flavor}"
                other = targets.setdefault((metadata.name, tag), relative)
                if other != relative:
                    raise MetadataError(f"{relative}: {metadata.name}:{tag} is already published by {other}")


def uses_apk_repository(directory: Path, flavor: str) -> bool:
    config = directory / ("apko.yaml" if flavor == "plain" else f"{flavor}.apko.yaml")
    if not config.is_file():
        config = directory / "apko.yaml"
    return config.is_file() and APK_REPOSITORY_URL in config.read_text(encoding="utf-8")




def is_source_built(directory: Path, flavor: str) -> bool:
    """Whether scripts/build_candidate.sh compiles a local melange recipe for this variant."""
    return (directory / "melange.yaml").is_file() or (directory / f"{flavor}.melange.yaml").is_file()


def uses_go_remediate(directory: Path) -> bool:
    return any("uses: go/remediate" in path.read_text(encoding="utf-8") for path in directory.glob("*melange.yaml"))


def uses_corepack_install(directory: Path) -> bool:
    return any("uses: corepack/install" in path.read_text(encoding="utf-8") for path in directory.glob("*melange.yaml"))


def uses_cargo_remediate(directory: Path) -> bool:
    return any("uses: cargo/remediate" in path.read_text(encoding="utf-8") for path in directory.glob("*melange.yaml"))


def version_key(version: str) -> tuple[int, ...]:
    return tuple(int(part) for part in version.split(".") if part.isdecimal()) or (0,)


def input_digest(directory: Path, flavor: str) -> str:
    digest = hashlib.sha256()
    digest.update(FINGERPRINT_VERSION.encode())
    digest.update(b"\0")
    digest.update(flavor.encode())
    shared_paths = set(GLOBAL_PATHS)
    if uses_apk_repository(directory, flavor):
        shared_paths |= APK_REPOSITORY_PATHS
    if uses_go_remediate(directory):
        shared_paths |= GO_REMEDIATE_PATHS
    if uses_corepack_install(directory):
        shared_paths |= COREPACK_INSTALL_PATHS
    if uses_cargo_remediate(directory):
        shared_paths |= CARGO_REMEDIATE_PATHS
    paths = sorted(
        {
            *(relative for relative in shared_paths if (ROOT / relative).is_file()),
            *(
                path.relative_to(ROOT).as_posix()
                for path in directory.rglob("*")
                if path.is_file()
                and path.name != "metadata.yaml"
                and not is_validation_path(path.relative_to(directory).as_posix())
            ),
        }
    )
    metadata = parse_metadata(directory / "metadata.yaml")
    if metadata.scan_identity:
        digest.update(b"\0scan-identity\0" + "\0".join(metadata.scan_identity).encode())
    if metadata.scan_package:
        digest.update(b"\0scan-package\0" + metadata.scan_package.encode())
    for relative in paths:
        digest.update(b"\0")
        digest.update(relative.encode())
        digest.update(b"\0")
        digest.update((ROOT / relative).read_bytes())
    return f"sha256:{digest.hexdigest()}"


def cached_images(path: Path | None, max_age: timedelta) -> dict[tuple[str, str], str]:
    if path is None:
        return {}
    document = json.loads(path.read_text(encoding="utf-8"))
    images = document.get("images")
    if not isinstance(images, list):
        raise MetadataError(f"{path}: catalog images must be an array")
    cutoff = datetime.now(UTC) - max_age
    cached: dict[tuple[str, str], str] = {}
    for image in images:
        if not isinstance(image, dict):
            continue
        try:
            validated_at = datetime.fromisoformat(str(image["validatedAt"]).replace("Z", "+00:00"))
        except (KeyError, ValueError):
            continue
        if validated_at.tzinfo is None or validated_at.utcoffset() is None:
            continue
        if validated_at < cutoff:
            continue
        name, version, fingerprint = image.get("name"), image.get("version"), image.get("inputDigest")
        if isinstance(name, str) and isinstance(version, str) and isinstance(fingerprint, str):
            cached[(name, version)] = fingerprint
    return cached


def published_identities(path: Path | None) -> dict[tuple[str, str], str | None]:
    """Every name and version the published catalog already carries, at any age, with its input digest."""
    if path is None:
        return {}
    document = json.loads(path.read_text(encoding="utf-8"))
    images = document.get("images")
    if not isinstance(images, list):
        raise MetadataError(f"{path}: catalog images must be an array")
    return {
        (image["name"], image["version"]): (
            image["inputDigest"] if isinstance(image.get("inputDigest"), str) else None
        )
        for image in images
        if isinstance(image, dict) and isinstance(image.get("name"), str) and isinstance(image.get("version"), str)
    }


def generate(
    base_ref: str | None,
    catalog_path: Path | None = None,
    max_age: timedelta = timedelta(hours=24),
    published_catalog: Path | None = None,
    remediation_target: str | None = None,
) -> Matrix:
    changed: set[str] = (
        {
            path
            for path in changed_paths(base_ref)
            if (not path.endswith("/metadata.yaml") or declares_scan_identity(path)) and not is_validation_path(path)
        }
        if base_ref and catalog_path is None
        else set()
    )
    global_changed = bool(changed & GLOBAL_PATHS)
    apk_repository_changed = bool(changed & APK_REPOSITORY_PATHS)
    go_remediate_changed = bool(changed & GO_REMEDIATE_PATHS)
    corepack_install_changed = bool(changed & COREPACK_INSTALL_PATHS)
    cargo_remediate_changed = bool(changed & CARGO_REMEDIATE_PATHS)
    scan_identity_changed = bool(changed & SCAN_IDENTITY_PATHS)
    cached = cached_images(catalog_path, max_age)
    published = published_identities(published_catalog)
    catalog = [(directory, parse_metadata(directory / "metadata.yaml")) for directory in image_directories()]
    latest = {
        metadata.name: max(
            (candidate.versions[0] for _, candidate in catalog if candidate.name == metadata.name),
            key=version_key,
        )
        for _, metadata in catalog
    }
    check_publish_targets(catalog, latest)
    samples = {
        (metadata.track, flavor): (
            GLOBAL_SAMPLES[(metadata.track, flavor)]
            if (metadata.track, flavor) in GLOBAL_SAMPLES
            else min(
                candidate_directory.relative_to(ROOT).as_posix()
                for candidate_directory, candidate in catalog
                if candidate.enabled and candidate.track == metadata.track and flavor in candidate.flavors
            )
        )
        for _, metadata in catalog
        if metadata.enabled
        for flavor in metadata.flavors
    }
    # Derived rather than pinned: a shared cargo change validates one consumer, and
    # selects nothing while no image consumes the pipeline yet.
    cargo_remediate_sample = ""
    if cargo_remediate_changed:
        cargo_remediate_sample = min(
            (
                candidate_directory.relative_to(ROOT).as_posix()
                for candidate_directory, candidate in catalog
                if candidate.enabled and uses_cargo_remediate(candidate_directory)
            ),
            default="",
        )
    # A SCAN_IDENTITY_PATHS change builds one sample per identity path: the melange recipe sample, and
    # the first pure APKO image that declares one, derived so it selects nothing extra while none does.
    scan_identity_samples: set[str] = set()
    if scan_identity_changed:
        scan_identity_samples = {SCAN_IDENTITY_SAMPLE} | {
            min(
                (
                    candidate_directory.relative_to(ROOT).as_posix()
                    for candidate_directory, candidate in catalog
                    if candidate.enabled and candidate.scan_package
                ),
                default=SCAN_IDENTITY_SAMPLE,
            )
        }
    entries: list[MatrixEntry] = []
    for directory, metadata in catalog:
        relative = directory.relative_to(ROOT).as_posix()
        directly_changed = any(path.startswith(f"{relative}/") for path in changed)
        required = directory / ("apko.yaml" if metadata.track == "wolfi" else "source.yaml")
        smoke_test = directory / "tests/test.sh"
        if not required.is_file() or not smoke_test.is_file():
            raise MetadataError(f"{relative}: missing {required.name} or tests/test.sh")
        if (
            metadata.track == "wolfi"
            and not (directory / "melange.yaml").is_file()
            and not (directory / "apko.lock.json").is_file()
        ):
            raise MetadataError(f"{relative}: missing apko.lock.json")
        if not metadata.enabled:
            continue
        platforms = "linux/amd64,linux/arm64"
        if metadata.track == "patched":
            platforms = ",".join(parse_source(required).platforms)
        for flavor in metadata.flavors:
            repository_changed = (
                apk_repository_changed
                and metadata.track == "wolfi"
                and uses_apk_repository(directory, flavor)
            )
            version = metadata.versions[0]
            tag_version = version if flavor == "plain" else f"{version}-{flavor}"
            target = f"{metadata.name}@{tag_version}"
            if remediation_target is not None and target != remediation_target:
                continue

            if catalog_path is None and base_ref and not directly_changed and (
                not repository_changed
                and not (published_catalog is not None and (metadata.name, tag_version) not in published)
                and not (go_remediate_changed and relative == GO_REMEDIATE_SAMPLE)
                and not (corepack_install_changed and relative == COREPACK_INSTALL_SAMPLE)
                and not (cargo_remediate_changed and relative == cargo_remediate_sample)
                and relative not in scan_identity_samples
                and (not global_changed or samples[(metadata.track, flavor)] != relative)
            ):
                continue
            fingerprint = input_digest(directory, flavor)
            if cached.get((metadata.name, tag_version)) == fingerprint and remediation_target != target:
                continue
            # A trusted main build already published these exact inputs, so the changed-image
            # delta has nothing left to build for this stream, even if the run that built it
            # did not fully succeed. Freshness rebuilds stay with the age-bounded `--catalog`.
            # SCAN_IDENTITY_PATHS are not part of the input digest, so their samples always build.
            if (
                published.get((metadata.name, tag_version)) == fingerprint
                and remediation_target != target
                and relative not in scan_identity_samples
            ):
                continue
            build_name = metadata.name if flavor == "plain" else f"{metadata.name}-{flavor}"
            is_latest = version == latest[metadata.name]
            entries.append(
                {
                    "name": metadata.name,
                    "build_name": build_name,
                    "flavor": flavor,
                    "track": metadata.track,
                    "context": relative,
                    "platforms": platforms,
                    "description": metadata.description,
                    "category": metadata.category,
                    "upstream": metadata.upstream,
                    "version": version,
                    "tag_version": tag_version,
                    "major": version.split(".")[0] if metadata.major and is_latest else "",
                    "latest": is_latest,
                    "owner": metadata.owner,
                    "source_built": metadata.track == "wolfi" and is_source_built(directory, flavor),
                    "evidence_file": (
                        f"dist/{build_name}/apko.lock.json"
                        if metadata.track == "wolfi"
                        else f"dist/{build_name}/source-resolved.json"
                    ),
                    "input_digest": fingerprint,
                }
            )
    if remediation_target is not None and len(entries) != 1:
        raise MetadataError(
            f"remediation target {remediation_target!r} must identify exactly one enabled image stream"
        )
    return {"include": entries}


def main() -> None:
    catalog_path: Path | None = None
    published_catalog: Path | None = None
    max_age = timedelta(hours=24)
    remediation_target: str | None = None
    arguments = sys.argv[1:]
    while len(arguments) >= 2 and arguments[-2] in {"--catalog", "--max-age-hours", "--published"}:
        option, value = arguments[-2:]
        arguments = arguments[:-2]
        if option == "--catalog":
            catalog_path = Path(value)
        elif option == "--published":
            published_catalog = Path(value)
        else:
            max_age = timedelta(hours=int(value))
    match arguments:
        case ["--all"]:
            base_ref = None
        case ["--changed", base_ref] if base_ref:
            pass
        case ["--remediate", remediation_target] if remediation_target:
            base_ref = None
        case _:
            raise SystemExit(
                "usage: gen_matrix.py --all | --changed BASE_REF | --remediate NAME@VERSION "
                "[--catalog CATALOG] [--max-age-hours HOURS] [--published CATALOG]"
            )
    print(
        json.dumps(
            generate(base_ref, catalog_path, max_age, published_catalog, remediation_target),
            separators=(",", ":"),
            sort_keys=True,
        )
    )


if __name__ == "__main__":
    main()
