#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
# Checks a maintenance agent change to .grype.yaml: it may only add ignores, each
# pinned to one exact package version with a sourced reason, and must keep every
# existing ignore and the rest of the file byte for byte. Removing or widening an
# ignore, or any other key, needs a person.
#
# How to run, with the file before and after the change:
#   python3 scripts/check_grype_additions.py OLD NEW

from __future__ import annotations

import re
import sys
from collections import Counter
from pathlib import Path

START = "  - vulnerability: "
# One ignore: vulnerability, package name, exact version and type, then a reason,
# either on one line or folded (>-) over lines indented by six spaces. YAML reads
# null, ~ and booleans as non-strings: Grype skips an empty package field when it
# matches, so `version: null` would ignore every version. None of them is a value.
# A one-line reason starts with a letter or digit, has no ` #` comment and no trailing blank,
# so it is never a quoted empty string, a comment or a padded null that YAML reads as no reason.
# It has no `: ` or `:<tab>` and does not end in `:`, which YAML reads as a mapping and refuses.
SCALAR = r"(?!(?i:null|~|true|false|yes|no|on|off)\n)"
RULE = re.compile(
    r"  - vulnerability: (?:CVE-\d{4}-\d+|GHSA(?:-[23456789cfghjmpqrvwx]{4}){3}|GO-\d{4}-\d+)\n"
    r"    package:\n"
    r"      name: " + SCALAR + r"[A-Za-z0-9][A-Za-z0-9._+/@-]*\n"
    r"      version: " + SCALAR + r"[A-Za-z0-9][A-Za-z0-9._+~:-]*\n"
    r"      type: " + SCALAR + r"[A-Za-z][A-Za-z-]*\n"
    r"    reason: (?:>-\n(?:      \S.*\n)+|" + SCALAR + r"(?![^\n]*(?:[ \t]#|:[ \t]|:\n))[A-Za-z0-9](?:[^\n]*\S)?\n)"
)
# The reason cites its evidence: an https link or a full commit id.
SOURCE = re.compile(r"https://\S+|\b[0-9a-f]{40}\b")


def split(text: str) -> tuple[str, list[str]]:
    head, *rest = text.split("\n" + START)
    return head + "\n", [START + block if block.endswith("\n") else START + block + "\n" for block in rest]


def main(old_path: str, new_path: str) -> None:
    old_head, old = split(Path(old_path).read_text())
    new_head, new = split(Path(new_path).read_text())
    if new_head != old_head:
        raise SystemExit("the change edits .grype.yaml outside its ignore entries")
    added = Counter(new)
    added.subtract(Counter(old))
    if any(count < 0 for count in added.values()):
        raise SystemExit("the change removes or edits an existing .grype.yaml ignore")
    for block in added.elements():
        if not RULE.fullmatch(block):
            first = block.splitlines()[0].strip()
            raise SystemExit(f"the new ignore '{first}' is not pinned to one package version with a reason")
        if not SOURCE.search(block.split("\n    reason: ", 1)[1]):
            first = block.splitlines()[0].strip()
            raise SystemExit(f"the new ignore '{first}' cites no source: give an https link or a full commit id")
    if not added.total():
        raise SystemExit("the change to .grype.yaml adds no ignore")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("usage: check_grype_additions.py OLD NEW")
    main(sys.argv[1], sys.argv[2])
