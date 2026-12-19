#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
# How to run:
#   uv run scripts/test_unused_suppressions.py

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from unused_suppressions import RULE, render  # noqa: E402

CONFIG = """ignore:
  - vulnerability: CVE-1
    package:
      name: demo
      version: 1.0
      type: apk
    reason: Old version.
  - vulnerability: CVE-1
    package:
      name: demo
      version: 2.0
      type: apk
    reason: >-
      Current version.
"""


def applied(vulnerability: str, name: str, version: str) -> dict:
    rule = {"vulnerability": vulnerability, "package": {"name": name, "version": version}}
    return {"ignoredMatches": [{"appliedIgnoreRules": [rule]}]}


def refused(config: str, scans: list[dict]) -> bool:
    try:
        _ = render(config, scans)
    except SystemExit:
        return True
    return False


def main() -> None:
    # Only the ignore for the version no image ships any more is reported.
    body = render(CONFIG, [applied("CVE-1", "demo", "2.0"), {"matches": []}])
    assert "1 of 2 `.grype.yaml` ignores" in body, body
    assert "- `CVE-1` demo 1.0" in body and "demo 2.0" not in body, body
    # Without scans every ignore would look unused, and an ignore that is not
    # version-pinned cannot be judged.
    assert refused(CONFIG, [])
    assert refused(CONFIG + "  - vulnerability: CVE-2\n    reason: Everywhere.\n", [{}])
    # Every ignore in the repository's own file is readable.
    real = (Path(__file__).resolve().parents[1] / ".grype.yaml").read_text(encoding="utf-8")
    assert RULE.findall(real) and not refused(real, [{}])


if __name__ == "__main__":
    main()
