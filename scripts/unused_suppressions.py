#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
# Prints the "Unused suppressions" section of the Image Dashboard: the
# .grype.yaml ignores that no scan of a published image applied. Each ignore is
# pinned to one package version, so it stops matching once every image has moved
# past that version, and can then be deleted.
#
# How to run, with the monitor-evidence-* artifacts of a full monitor run in DIR:
#   uv run scripts/unused_suppressions.py .grype.yaml DIR

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

RULE = re.compile(
    r"^  - vulnerability: (\S+)\n    package:\n      name: (\S+)\n      version: (\S+)\n", re.M
)
# The section follows a dashboard body of up to 60 KiB and the factory section,
# under GitHub's 65536 character limit, so it stays below about 1.5 KiB.
ROWS = 10
WIDTH = 120


def render(config: str, scans: list[dict]) -> str:
    rules = RULE.findall(config)
    # An ignore this cannot read would never be reported, so refuse to guess.
    if not scans or len(rules) != len(re.findall(r"^  - ", config, re.M)):
        raise SystemExit("no scans, or a .grype.yaml ignore without vulnerability, name and version")
    used = {
        (rule.get("vulnerability"), rule.get("package", {}).get("name"), rule.get("package", {}).get("version"))
        for scan in scans
        for match in scan.get("ignoredMatches") or []
        for rule in match.get("appliedIgnoreRules") or []
    }
    unused = [rule for rule in rules if rule not in used]
    lines = [
        "## Unused suppressions",
        "",
        f"{len(unused)} of {len(rules)} `.grype.yaml` ignores matched no published image in this run. "
        "An ignore added for a build that has not published yet is listed until it does.",
        "",
    ]
    lines += [
        f"- `{vulnerability}` {name} {version}"[:WIDTH]
        for vulnerability, name, version in unused[:ROWS]
    ]
    if len(unused) > ROWS:
        lines.append(f"- and {len(unused) - ROWS} more")
    return "\n".join(lines) + "\n"


def main() -> None:
    if len(sys.argv) != 3:
        raise SystemExit("usage: unused_suppressions.py GRYPE_YAML EVIDENCE_DIR")
    scans = [
        json.loads(path.read_text(encoding="utf-8"))
        for path in sorted(Path(sys.argv[2]).rglob("scan-*.json"))
    ]
    _ = sys.stdout.write(render(Path(sys.argv[1]).read_text(encoding="utf-8"), scans))


if __name__ == "__main__":
    main()
