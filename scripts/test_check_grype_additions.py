#!/usr/bin/env python3
import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("check_grype_additions.py")
OLD = """ignore:
  - vulnerability: CVE-2025-1
    package:
      name: zlib
      version: 1.3.2-r3
      type: apk
    reason: Advisory applies to RubyGems zlib.
"""
ADD = """  - vulnerability: CVE-2026-133565
    package:
      name: erlang/otp
      version: 28.5.0.10
      type: UnknownPackage
    reason: >-
      Fixed by commit 5857c1940fe5db0521d8b938acd1813c89c1f0d2, which tag OTP-28.5.0.10 contains.
"""


def run(old: str, new: str) -> subprocess.CompletedProcess[str]:
    with tempfile.TemporaryDirectory() as work:
        Path(work, "old").write_text(old)
        Path(work, "new").write_text(new)
        return subprocess.run(
            [sys.executable, SCRIPT, Path(work, "old"), Path(work, "new")], capture_output=True, text=True
        )


def accepted(name: str, new: str) -> None:
    result = run(OLD, new)
    assert result.returncode == 0, f"{name}: {result.stderr}"


def rejected(name: str, new: str, reason: str) -> None:
    result = run(OLD, new)
    assert result.returncode != 0 and reason in result.stderr, f"{name}: {result.stderr}"


accepted("a pinned ignore with a folded reason", OLD + ADD)
accepted("a pinned ignore before the existing one", "ignore:\n" + ADD + OLD.removeprefix("ignore:\n"))
accepted("a one-line reason", OLD + ADD.replace(">-\n      Fixed", "Fixed"))
accepted("a link as the reason", OLD + ADD.split("    reason")[0] + "    reason: https://example.test/a\n")
rejected("a placeholder reason", OLD + ADD.split("    reason")[0] + "    reason: x\n", "cites no source")
rejected("a reason with a short commit id", OLD + ADD.replace("5857c1940fe5db0521d8b938acd1813c89c1f0d2", "5857c194"), "cites no source")
for text in ("Source: https://example.test/a", "Source:\thttps://example.test/a", "See https://example.test/a\t# x",
             "See https://example.test/a for why:"):
    rejected(f"one-line reason {text}", OLD + ADD.split("    reason")[0] + f"    reason: {text}\n", "not pinned")
rejected("a removed ignore", "ignore:\n" + ADD, "removes or edits an existing")
rejected("a widened version", OLD.replace("1.3.2-r3", "1.3.2-r4") + ADD, "removes or edits an existing")
rejected("a range", OLD + ADD.replace("28.5.0.10\n", "< 29\n"), "not pinned to one package version")
rejected("no version", OLD + ADD.replace("      version: 28.5.0.10\n", ""), "not pinned to one package version")
rejected("no reason", OLD + ADD.split("    reason")[0], "not pinned to one package version")
rejected("an empty folded reason", OLD + ADD.split("    reason")[0] + "    reason: >-\n", "not pinned")
rejected("an extra key", OLD + ADD.replace("    reason", "    fix-state: unknown\n    reason"), "not pinned")
rejected("a rule by fix state alone", OLD + "  - vulnerability: CVE-2026-2\n    fix-state: unknown\n", "not pinned")
rejected("a new top-level key", OLD + ADD + "only-fixed: true\n", "not pinned")
rejected("a header change", "only-fixed: true\n" + OLD + ADD, "outside its ignore entries")
rejected("no new ignore", OLD, "adds no ignore")
for field, value in [("name", "erlang/otp"), ("version", "28.5.0.10"), ("type", "UnknownPackage")]:
    for word in ("null", "NULL", "true", "No"):
        rejected(f"{field} {word}", OLD + ADD.replace(f"{field}: {value}", f"{field}: {word}"), "not pinned")
for word in ("null", "~", "False", '""', "''", "# x", "null # x", "~ # x", "Wrong match # x", "!!str x", "*anchor", "null ", "~\t", "No "):
    rejected(f"reason {word}", OLD + ADD.split("    reason")[0] + f"    reason: {word}\n", "not pinned")
accepted("a version that starts like a keyword", OLD + ADD.replace("28.5.0.10", "nullable-1.0"))
print("passed scripts/test_check_grype_additions.py")
