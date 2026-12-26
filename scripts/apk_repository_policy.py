#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.13"
# dependencies = []
# ///
# How to run:
#   uv run scripts/apk_repository_policy.py REPOSITORY KEYS MANIFEST_SHA256

from __future__ import annotations

import base64
import hashlib
import json
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Final

from apk_archive import ARCHITECTURES, IndexRecord, PackageInfo, index_records, package_info, read_archive

OPENSSL_FIPS_PACKAGE: Final = "openssl-fips-provider"
GOSU_PACKAGE: Final = "gosu"
MAX_SPDX_SIZE: Final = 64 * 1024
ELF_MACHINES: Final = {"x86_64": 62, "aarch64": 183}
MELANGE_RECIPE_FIELDS: Final = (
    b"vars:\n",
    b"  source-commit: 17a2c5111864d8e016c5f2d29c40a3746b559e9d\n",
    b'  certificate: "4985"\n',
)
REQUIRED_FILES: Final = frozenset(
    {
        "usr/lib/ossl-modules/fips.so",
        "usr/bin/openssl-fips-activate",
        "usr/share/openssl-fips/fips.so.sha256",
        "usr/share/openssl-fips/openssl-fips.cnf.in",
    }
)
PAYLOAD_DIRECTORIES: Final = frozenset(
    {
        "usr",
        "usr/bin",
        "usr/lib",
        "usr/lib/ossl-modules",
        "usr/share",
        "usr/share/openssl-fips",
        "var",
        "var/lib",
        "var/lib/db",
        "var/lib/db/sbom",
    }
)
GOSU_REVISIONS: Final = {
    "1.19-r0": (
        (
            b"vars:\n",
            b"  go-version: go1.26.5\n",
            b"  source-commit: 6456aaa0f3c854d199d0f037f068eb97515b7513\n",
            b"  x-sys-version: v0.44.0\n",
            b"expected-sha256: 33d7537d588ea49458b9509bcf4554bdf5ceacc66da71e5caa1058ea3b689c3b\n",
            b"toolchain_sha256=5c2c3b16caefa1d968a94c1daca04a7ca301a496d9b086e17ad77bb81393f053\n",
            b"toolchain_sha256=fe4789e92b1f33358680864bbe8704289e7bb5fc207d80623c308935bd696d49\n",
            b"expected=8db7d29ba324c44235b2407ec826f955a7025da25f2832cdab8e0cbcbcbc6025\n",
            b"expected=420aa319c70e55403461e67ea2f1b50159b7b8c07317567c5c62397f2abdc859\n",
        ),
        {
            "x86_64": "8db7d29ba324c44235b2407ec826f955a7025da25f2832cdab8e0cbcbcbc6025",
            "aarch64": "420aa319c70e55403461e67ea2f1b50159b7b8c07317567c5c62397f2abdc859",
        },
    ),
    "1.19-r1": (
        (
            b"vars:\n",
            b"  go-version: go1.27.1\n",
            b"  source-commit: 6456aaa0f3c854d199d0f037f068eb97515b7513\n",
            b"  x-sys-version: v0.44.0\n",
            b"expected-sha256: 33d7537d588ea49458b9509bcf4554bdf5ceacc66da71e5caa1058ea3b689c3b\n",
            b"toolchain_sha256=63d339f0da5ab53635a56f2490a7984dfe12dfcff22ad749f63edaf590168445\n",
            b"toolchain_sha256=3450b45a3f9ee8568792736a5c5e70a1f2e9b36c35a8f74958c03e51d7d92bec\n",
            b"expected=80240f7a59b9f73624ea615a583f7a11f26fd6f49585eed84ff000692c0fe0d3\n",
            b"expected=0b7e07759394360077fc6138729e86339468f6305a37448c1de3849eb725a4be\n",
        ),
        {
            "x86_64": "80240f7a59b9f73624ea615a583f7a11f26fd6f49585eed84ff000692c0fe0d3",
            "aarch64": "0b7e07759394360077fc6138729e86339468f6305a37448c1de3849eb725a4be",
        },
    ),
    "1.19-r2": (
        (
            b"vars:\n",
            b"  go-version: go1.27.2\n",
            b"  source-commit: 6456aaa0f3c854d199d0f037f068eb97515b7513\n",
            b"  x-sys-version: v0.44.0\n",
            b"  moby-sys-user-version: v0.4.1\n",
            b"expected-sha256: 33d7537d588ea49458b9509bcf4554bdf5ceacc66da71e5caa1058ea3b689c3b\n",
            b"toolchain_sha256=ecbadb99091a3f46e31f5f934b068b1864eafa7995211b39eaddf76996045fe5\n",
            b"toolchain_sha256=94f3e30b8e374bc285e7dadc11e0865726b9bc6e85b841ccceaabc0214c6b7c8\n",
            b"expected=b0b82bb02e5d240534facd299ef1124ec0f220253e05ba4e1b7abfadc2d60d7a\n",
            b"expected=4001b2743924e7dc43e68685712ab87899b065faaa76b961516a0f87db3c5ba1\n",
        ),
        {
            "x86_64": "b0b82bb02e5d240534facd299ef1124ec0f220253e05ba4e1b7abfadc2d60d7a",
            "aarch64": "4001b2743924e7dc43e68685712ab87899b065faaa76b961516a0f87db3c5ba1",
        },
    ),
    "1.19-r3": (
        (
            b"vars:\n",
            b"  go-version: go1.27.3\n",
            b"  source-commit: 6456aaa0f3c854d199d0f037f068eb97515b7513\n",
            b"  x-sys-version: v0.44.0\n",
            b"  moby-sys-user-version: v0.4.1\n",
            b"expected-sha256: 33d7537d588ea49458b9509bcf4554bdf5ceacc66da71e5caa1058ea3b689c3b\n",
            b"toolchain_sha256=65efbc80fdc1fa2cd2631cad5b481777a68e8725f34e89f50fc6ac714e379b40\n",
            b"toolchain_sha256=a06e99309dbcbdca1a8ccd2282c3ee146e55930886e26b4f1193269587165f49\n",
            b"expected=5361b0f18e47d19130845ab42e853b218414bfcb97c548c1cc26d284f83e8cea\n",
            b"expected=f7561674748c361e192375e5a0eddadd07f2683055431396c61a580004122f69\n",
        ),
        {
            "x86_64": "5361b0f18e47d19130845ab42e853b218414bfcb97c548c1cc26d284f83e8cea",
            "aarch64": "f7561674748c361e192375e5a0eddadd07f2683055431396c61a580004122f69",
        },
    ),
    "1.19-r4": (
        (
            b"vars:\n",
            b"  go-version: go1.27.4\n",
            b"  source-commit: 6456aaa0f3c854d199d0f037f068eb97515b7513\n",
            b"  x-sys-version: v0.44.0\n",
            b"  moby-sys-user-version: v0.4.1\n",
            b"expected-sha256: 33d7537d588ea49458b9509bcf4554bdf5ceacc66da71e5caa1058ea3b689c3b\n",
            b"toolchain_sha256=7226736c2339719cda28fbf3a54d71aa63bcefe376e98cef00034268dab24840\n",
            b"toolchain_sha256=3392582988a273a87ab5043ee1b2c9c17a2c3c00580bf9326c47a2e0aaaeac92\n",
            b"expected=14b4a2520611d860785096c0d9a59f6d3a0cfbe6b9421502653e8fa1b62ba6ff\n",
            b"expected=9c46abdbfdf93c2ea11b532bf9225d482dcb2b50accaf889a5f78beac4449a57\n",
        ),
        {
            "x86_64": "14b4a2520611d860785096c0d9a59f6d3a0cfbe6b9421502653e8fa1b62ba6ff",
            "aarch64": "9c46abdbfdf93c2ea11b532bf9225d482dcb2b50accaf889a5f78beac4449a57",
        },
    ),
    "1.19-r5": (
        (
            b"vars:\n",
            b"  go-version: go1.27.5\n",
            b"  source-commit: 6456aaa0f3c854d199d0f037f068eb97515b7513\n",
            b"  x-sys-version: v0.44.0\n",
            b"  moby-sys-user-version: v0.4.1\n",
            b"expected-sha256: 33d7537d588ea49458b9509bcf4554bdf5ceacc66da71e5caa1058ea3b689c3b\n",
            b"toolchain_sha256=174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91\n",
            b"toolchain_sha256=6646f0fca41f88090aef3ebbfc2b93a80b33c329f16f8a140302809eea0ebbdb\n",
            b"expected=2acfd30a52f5659686cd2a958d56fe2629b0c910b02673e06e74ea9c9fef2364\n",
            b"expected=3616c21bd25efb8c0a1c5fc7d711dd8702ed5744af199e83a30abcb4f4245b00\n",
        ),
        {
            "x86_64": "2acfd30a52f5659686cd2a958d56fe2629b0c910b02673e06e74ea9c9fef2364",
            "aarch64": "3616c21bd25efb8c0a1c5fc7d711dd8702ed5744af199e83a30abcb4f4245b00",
        },
    ),
}
GOSU_REQUIRED_FILES: Final = frozenset({"usr/bin/gosu"})
GOSU_PAYLOAD_DIRECTORIES: Final = frozenset({"usr", "usr/bin", "var", "var/lib", "var/lib/db", "var/lib/db/sbom"})


def safe_name(name: str) -> bool:
    path = Path(name)
    return not path.is_absolute() and ".." not in path.parts and name not in {"", "."}


def expected_control_digest(control: bytes) -> str:
    return "Q1" + base64.b64encode(hashlib.sha1(control).digest()).decode("ascii")


def verify(archive: Path, keys: Path) -> None:
    if len(tuple(keys.glob("*.pub"))) != 1:
        raise ValueError("keys directory must contain exactly one public key")
    apk = shutil.which("apk")
    command = [apk, "--keys-dir", str(keys), "verify", str(archive)] if apk else [
        "docker",
        "run",
        "--rm",
        "-v",
        f"{keys.resolve()}:/keys:ro",
        "-v",
        f"{archive.parent.resolve()}:/repository:ro",
        "cgr.dev/chainguard/wolfi-base@sha256:003627df3c1e1bba0c4116afcddb314aca9594ee2328c7e876a8081a6c988b2e",
        "apk",
        "--keys-dir",
        "/keys",
        "verify",
        f"/repository/{archive.name}",
    ]
    result = subprocess.run(command, capture_output=True, text=True, check=False)
    if result.returncode:
        raise ValueError(f"signature verification failed: {archive.name}")


def payload_files(info: PackageInfo, required: frozenset[str], directories: frozenset[str]) -> dict[str, bytes]:
    files = {entry.name: entry.contents for entry in info.payload if entry.contents is not None}
    payload_directories = {entry.name for entry in info.payload if entry.contents is None}
    spdx = f"var/lib/db/sbom/{info.name}-{info.version}.spdx.json"
    spdx_contents = files.get(spdx)
    if len(info.payload) != len(files) + len(payload_directories) or set(files) != required | {spdx} or payload_directories != directories or spdx_contents is None or not 0 < len(spdx_contents) <= MAX_SPDX_SIZE:
        raise ValueError(f"invalid {info.name} payload")
    return files


def native_elf(contents: bytes, architecture: str) -> bool:
    return len(contents) >= 20 and contents[:5] == b"\x7fELF\x02" and contents[5] == 1 and int.from_bytes(contents[18:20], "little") == ELF_MACHINES[architecture]


def validate_openssl_fips(info: PackageInfo) -> None:
    if not all(field in info.recipe.contents for field in MELANGE_RECIPE_FIELDS):
        raise ValueError("invalid OpenSSL FIPS recipe")
    module = payload_files(info, REQUIRED_FILES, PAYLOAD_DIRECTORIES).get("usr/lib/ossl-modules/fips.so", b"")
    if not native_elf(module, info.architecture):
        raise ValueError("invalid FIPS module ELF")


def validate_gosu(info: PackageInfo) -> None:
    revision = GOSU_REVISIONS.get(info.version)
    if revision is None:
        raise ValueError("unexpected gosu package version")
    recipe_fields, binary_sha256 = revision
    if not all(field in info.recipe.contents for field in recipe_fields):
        raise ValueError("invalid gosu recipe")
    binary = payload_files(info, GOSU_REQUIRED_FILES, GOSU_PAYLOAD_DIRECTORIES).get("usr/bin/gosu", b"")
    if not native_elf(binary, info.architecture):
        raise ValueError("invalid gosu ELF")
    if not all(entry.mode & 0o111 for entry in info.payload if entry.name == "usr/bin/gosu"):
        raise ValueError("gosu binary is not executable")
    if hashlib.sha256(binary).hexdigest() != binary_sha256[info.architecture]:
        raise ValueError("unexpected gosu binary checksum")


def validate_package(info: PackageInfo) -> PackageInfo:
    if info.name == OPENSSL_FIPS_PACKAGE:
        validate_openssl_fips(info)
    elif info.name == GOSU_PACKAGE:
        validate_gosu(info)
    return info


def checked_package(apk: Path, architecture: str) -> PackageInfo:
    return validate_package(package_info(read_archive(apk), architecture))


def validate(repository: Path, keys: Path, manifest_digest: str) -> None:
    manifest_path = repository / "manifest.json"
    if hashlib.sha256(manifest_path.read_bytes()).hexdigest() != manifest_digest:
        raise ValueError("external manifest digest mismatch")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    architectures = manifest.get("architectures") if isinstance(manifest, dict) else None
    if not isinstance(architectures, list) or len(architectures) != len(ARCHITECTURES) or set(architectures) != ARCHITECTURES:
        raise ValueError("unexpected architecture set")
    packages = manifest.get("packages")
    if not isinstance(packages, list):
        raise ValueError("invalid manifest package list")
    listed: set[str] = set()
    by_identity: dict[tuple[str, str], PackageInfo] = {}
    versions: dict[str, str] = {}
    for package in packages:
        if not isinstance(package, dict):
            raise ValueError("invalid manifest package")
        architecture = package.get("architecture")
        name = package.get("name")
        version = package.get("version")
        epoch = package.get("epoch")
        relative = package.get("path")
        digest = package.get("sha256")
        legacy_identity = all(field not in package for field in ("name", "version", "epoch"))
        if architecture not in ARCHITECTURES or not isinstance(relative, str) or not isinstance(digest, str) or (not legacy_identity and (not isinstance(name, str) or not isinstance(version, str) or type(epoch) is not int)):
            raise ValueError("invalid manifest fields")
        if not safe_name(relative) or Path(relative).parts[0] != architecture:
            raise ValueError("unsafe manifest path")
        apk = repository / relative
        data = read_archive(apk)
        if hashlib.sha256(data).hexdigest() != digest:
            raise ValueError(f"manifest digest mismatch: {relative}")
        verify(apk, keys)
        info = validate_package(package_info(data, architecture))
        if not legacy_identity and (name, version, epoch) != (info.name, info.version, info.epoch):
            raise ValueError("manifest package identity mismatch")
        identity = (info.name, architecture)
        if relative in listed or identity in by_identity or versions.setdefault(info.name, info.version) != info.version:
            raise ValueError("duplicate package")
        listed.add(relative)
        by_identity[identity] = info
    actual = {path.relative_to(repository).as_posix() for path in repository.glob("*/*.apk")}
    if not versions or actual != listed or any({architecture for (package_name, architecture) in by_identity if package_name == name} != ARCHITECTURES for name in versions):
        raise ValueError("manifest package set mismatch")
    for architecture in ARCHITECTURES:
        index = repository / architecture / "APKINDEX.tar.gz"
        verify(index, keys)
        records = index_records(read_archive(index))
        expected = {
            IndexRecord(info.name, info.version, architecture, expected_control_digest(info.control), info.size)
            for (package_name, package_architecture), info in by_identity.items()
            if package_architecture == architecture
        }
        if len(records) != len(expected) or set(records) != expected:
            raise ValueError(f"index binding mismatch: {architecture}")


def main() -> None:
    if len(sys.argv) != 4:
        raise SystemExit("usage: apk_repository_policy.py REPOSITORY KEYS MANIFEST_SHA256")
    validate(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3])


if __name__ == "__main__":
    main()
