"""Remove the unused sqlx-mysql optional dependency from the sqlx manifests.

influxdb3_core's data_types crate depends on sqlx with the default features
plus postgres, sqlite and uuid. sqlx never enables its mysql feature, and
`cargo tree` confirms sqlx-mysql is not compiled, but `cargo metadata` still
resolves the optional sqlx-mysql dependency into the graph that
cargo-auditable records in the binary. sqlx-mysql 0.8.6 requires rsa 0.9,
which carries GHSA-c38w-74pg-36hr (fixed in rsa 0.10.0).

sqlx-macros-core repeats the same optional sqlx-mysql dependency and mysql
feature mapping, so both crates are patched together to keep the resolved
metadata graph free of the unused crate. Patch copies with the optional
dependency and its feature references removed, then point the root
Cargo.toml at them. Run from the checkout root after thrift-floor.py; the
caller relocks the workspace afterwards.
"""

import glob
import os
import pathlib
import re
import shutil
import subprocess
import tomllib

ROOT = pathlib.Path("/tmp/influx-patched")
NAMES = ("sqlx", "sqlx-macros-core")

with open("Cargo.lock", "rb") as handle:
    lock = tomllib.load(handle)
versions = {}
for package in lock["package"]:
    if package["name"] in NAMES and package.get("source", "").startswith("registry+"):
        versions[package["name"]] = package["version"]
assert set(versions) == set(NAMES), versions

subprocess.run(["cargo", "fetch"], check=True)
home = os.environ.get("CARGO_HOME") or os.path.expanduser("~/.cargo")

ROOT.mkdir(parents=True, exist_ok=True)
dependency_block = re.compile(r"\n\[dependencies\.sqlx-mysql\]\n(?:[^\n]+\n)*?(?=\n\[|\Z)")
weak_feature = re.compile(r'^\s*"sqlx-mysql\?/[^"]*",?\s*$')
direct_feature = re.compile(r'^\s*"sqlx-mysql",?\s*$')
mysql_feature_reference = re.compile(r'^\s*"mysql",?\s*$')
mysql_feature_block = re.compile(r"\nmysql = \[\n(?:[^\]\n]*\n)*?\]|\nmysql = \[[^\]]*\]")

patched = {}
for name in NAMES:
    (source,) = glob.glob(f"{home}/registry/src/*/{name}-{versions[name]}")
    target = ROOT / name
    if target.exists():
        shutil.rmtree(target)
    shutil.copytree(source, target)
    manifest = target / "Cargo.toml"
    text = manifest.read_text()
    text, count = dependency_block.subn("\n", text)
    assert count == 1, (name, count)
    text, _ = mysql_feature_block.subn("", text)
    lines = [line for line in text.splitlines(keepends=True)
             if not weak_feature.match(line) and not direct_feature.match(line)
             and not mysql_feature_reference.match(line)]
    text = "".join(lines)
    assert "sqlx-mysql" not in text, (name, [l for l in text.splitlines() if "sqlx-mysql" in l])
    data = tomllib.loads(text)
    assert "sqlx-mysql" not in data.get("dependencies", {}), name
    assert "mysql" not in data.get("features", {}), name
    manifest.write_text(text)
    patched[name] = target

manifest = pathlib.Path("Cargo.toml")
lines = manifest.read_text().splitlines(keepends=True)
index = next(i for i, line in enumerate(lines) if line.strip() == "[patch.crates-io]")
assert not any(any(line.strip().startswith(name + " =") for name in NAMES) for line in lines)
insertion = [f'{name} = {{ path = "{patched[name]}" }}\n' for name in NAMES]
lines[index + 1:index + 1] = insertion
manifest.write_text("".join(lines))
