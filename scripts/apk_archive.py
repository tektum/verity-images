from __future__ import annotations

import hashlib
import io
import tarfile
import zlib
from dataclasses import dataclass
from pathlib import Path
from typing import Final

ARCHITECTURES: Final = frozenset({"x86_64", "aarch64"})
MAX_ARCHIVE_SIZE: Final = 64 * 1024 * 1024
MAX_MEMBER_SIZE: Final = 32 * 1024 * 1024
MAX_ENTRIES: Final = 128
MAX_ENTRY_SIZE: Final = MAX_MEMBER_SIZE
# Melange embeds expanded pipelines, not just the short source recipe.
MAX_MELANGE_RECIPE_SIZE: Final = 1024 * 1024
MELANGE_RECIPE: Final = ".melange.yaml"


@dataclass(frozen=True, slots=True)
class GzipMember:
    compressed: bytes
    plain: bytes


@dataclass(frozen=True, slots=True)
class TarEntry:
    name: str
    contents: bytes | None
    mode: int = 0


@dataclass(frozen=True, slots=True)
class PayloadLimits:
    member: int
    entries: int


DEFAULT_PAYLOAD_LIMITS: Final = PayloadLimits(MAX_MEMBER_SIZE, MAX_ENTRIES)
# Raised only for named packages and applied only after the control archive
# names the package. verity-nodejs-24 ships an 84 MiB node binary and about
# 120 header files.
PAYLOAD_LIMITS: Final = {"verity-nodejs-24": PayloadLimits(128 * 1024 * 1024, 512)}
# The signed repository archive holds every package for every architecture. It
# keeps the 64 MiB package bound plus room for one full package archive per
# architecture of each package with raised payload limits: 192 MiB today.
MAX_REPOSITORY_ARCHIVE_SIZE: Final = MAX_ARCHIVE_SIZE * (1 + len(ARCHITECTURES) * len(PAYLOAD_LIMITS))


@dataclass(frozen=True, slots=True)
class RecipeInfo:
    name: str
    version: str
    epoch: int
    contents: bytes


@dataclass(frozen=True, slots=True)
class PackageInfo:
    name: str
    version: str
    epoch: int
    architecture: str
    recipe: RecipeInfo
    payload: tuple[TarEntry, ...]
    control: bytes
    size: int


@dataclass(frozen=True, slots=True)
class IndexRecord:
    name: str
    version: str
    architecture: str
    control: str
    size: int


def read_archive(path: Path, limit: int = MAX_ARCHIVE_SIZE) -> bytes:
    if path.stat().st_size > limit:
        raise ValueError("invalid compressed archive size")
    return path.read_bytes()


def inflate_member(data: bytes, limit: int = MAX_MEMBER_SIZE) -> tuple[GzipMember, bytes]:
    """The first gzip member of data, at most limit bytes inflated, and the bytes after it."""
    inflater = zlib.decompressobj(16 + zlib.MAX_WBITS)
    try:
        plain = inflater.decompress(data, limit + 1)
        if inflater.unconsumed_tail:
            raise ValueError("invalid gzip member")
        plain += inflater.flush()
    except zlib.error as error:
        raise ValueError("invalid gzip member") from error
    consumed = len(data) - len(inflater.unused_data)
    if not inflater.eof or consumed == 0 or len(plain) > limit:
        raise ValueError("invalid gzip member")
    return GzipMember(data[:consumed], plain), inflater.unused_data


def gzip_members(data: bytes, count: int) -> tuple[GzipMember, ...]:
    if not data or len(data) > MAX_ARCHIVE_SIZE:
        raise ValueError("invalid compressed archive size")
    members: list[GzipMember] = []
    remaining = data
    while remaining:
        if len(members) >= count:
            raise ValueError("unexpected gzip member count")
        member, remaining = inflate_member(remaining)
        members.append(member)
    if len(members) != count:
        raise ValueError("unexpected gzip member count")
    return tuple(members)


def safe_name(name: str) -> bool:
    path = Path(name)
    return not path.is_absolute() and ".." not in path.parts and name not in {"", "."}


def tar_entries(raw: bytes, limits: PayloadLimits = DEFAULT_PAYLOAD_LIMITS) -> tuple[TarEntry, ...]:
    try:
        with tarfile.open(fileobj=io.BytesIO(raw), mode="r:") as archive:
            entries: list[TarEntry] = []
            for entry in archive:
                if len(entries) >= limits.entries or not safe_name(entry.name) or entry.issym() or entry.islnk() or entry.isdev():
                    raise ValueError("unsafe tar entry")
                if entry.size > limits.member:
                    raise ValueError("oversized tar entry")
                if entry.isfile():
                    source = archive.extractfile(entry)
                    if source is None:
                        raise ValueError("unreadable tar entry")
                    entries.append(TarEntry(entry.name, source.read(), entry.mode))
                elif entry.isdir():
                    entries.append(TarEntry(entry.name, None, entry.mode))
                else:
                    raise ValueError("unsupported tar entry")
    except (tarfile.TarError, OSError) as error:
        raise ValueError("invalid tar archive") from error
    return tuple(entries)


def tar_files(raw: bytes) -> tuple[tuple[str, bytes], ...]:
    return tuple((entry.name, entry.contents) for entry in tar_entries(raw) if entry.contents is not None)


def fields(raw: bytes) -> dict[str, str]:
    try:
        return dict(line.split(" = ", maxsplit=1) for line in raw.decode("utf-8").splitlines() if " = " in line)
    except UnicodeDecodeError as error:
        raise ValueError("invalid package metadata") from error


def recipe_info(raw: bytes) -> RecipeInfo:
    if not 0 < len(raw) <= MAX_MELANGE_RECIPE_SIZE:
        raise ValueError("invalid package recipe")
    try:
        lines = raw.decode("utf-8").splitlines()
    except UnicodeDecodeError as error:
        raise ValueError("invalid package recipe") from error
    values: dict[str, str] = {}
    in_package = False
    for line in lines:
        if line == "package:":
            in_package = True
        elif in_package and not line.startswith("  "):
            break
        elif in_package and line.startswith("  ") and not line.startswith("    ") and ": " in line:
            key, value = line[2:].split(": ", maxsplit=1)
            if key in {"name", "version", "epoch"}:
                if key in values:
                    raise ValueError("invalid package recipe")
                values[key] = value.strip('"')
    epoch = values.get("epoch", "")
    if not values.get("name") or not values.get("version") or not epoch.isdecimal():
        raise ValueError("invalid package recipe")
    return RecipeInfo(values["name"], values["version"], int(epoch), raw)


def package_info(data: bytes, architecture: str) -> PackageInfo:
    if not data or len(data) > MAX_ARCHIVE_SIZE:
        raise ValueError("invalid compressed archive size")
    # The payload limit depends on the package name, so the members are
    # inflated in order and the payload only after the control archive.
    _, remaining = inflate_member(data)
    if not remaining:
        raise ValueError("unexpected gzip member count")
    control, remaining = inflate_member(remaining)
    if not remaining:
        raise ValueError("unexpected gzip member count")
    control_entries = tar_entries(control.plain)
    control_files = {entry.name: entry.contents for entry in control_entries if entry.contents is not None}
    if set(control_files) != {".PKGINFO", MELANGE_RECIPE} or len(control_entries) != len(control_files):
        raise ValueError("invalid control archive")
    metadata = fields(control_files[".PKGINFO"])
    name, version = metadata.get("pkgname", ""), metadata.get("pkgver", "")
    package_version, separator, epoch = version.rpartition("-r")
    recipe_contents = control_files.get(MELANGE_RECIPE)
    if not name or not package_version or not separator or not epoch.isdecimal() or recipe_contents is None:
        raise ValueError("invalid control archive")
    recipe = recipe_info(recipe_contents)
    release = int(epoch)
    if (recipe.name, recipe.version, recipe.epoch) != (name, package_version, release):
        raise ValueError("package recipe identity mismatch")
    limits = PAYLOAD_LIMITS.get(name, DEFAULT_PAYLOAD_LIMITS)
    payload, remaining = inflate_member(remaining, limits.member)
    if remaining:
        raise ValueError("unexpected gzip member count")
    if metadata.get("arch") != architecture or metadata.get("datahash") != hashlib.sha256(payload.compressed).hexdigest():
        raise ValueError("invalid package metadata")
    payload_entries = tar_entries(payload.plain, limits)
    return PackageInfo(name, version, release, architecture, recipe, payload_entries, control.compressed, len(data))


def index_records(data: bytes) -> tuple[IndexRecord, ...]:
    signature, index = gzip_members(data, 2)
    del signature
    files = tar_files(index.plain)
    if not files or files[0][0] != "APKINDEX" or {name for name, _ in files} - {"APKINDEX", "DESCRIPTION"}:
        raise ValueError("invalid index archive")
    records: list[IndexRecord] = []
    for paragraph in files[0][1].decode("utf-8").strip().split("\n\n"):
        values = dict(line.split(":", maxsplit=1) for line in paragraph.splitlines() if ":" in line)
        try:
            records.append(IndexRecord(values["P"], values["V"], values["A"], values["C"], int(values["S"])))
        except (KeyError, ValueError) as error:
            raise ValueError("invalid index record") from error
    if not records:
        raise ValueError("empty index")
    return tuple(records)
