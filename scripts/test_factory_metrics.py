#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
# How to run:
#   uv run scripts/test_factory_metrics.py

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from factory_metrics import render  # noqa: E402


def pull(branch: str, state: str, *, bot: bool = True, created: int = 10, merged: int = 0) -> dict:
    return {
        "author": {"is_bot": bot},
        "headRefName": branch,
        "state": state,
        "createdAt": f"2026-12-{created:02d}T00:00:00Z",
        "mergedAt": f"2026-12-{created:02d}T{merged:02d}:00:00Z" if state == "MERGED" else None,
    }


def issue(label: str, *, created: int = 10, closed_hour: int | None = None) -> dict:
    return {
        "labels": [{"name": label}],
        "createdAt": f"2026-12-{created:02d}T00:00:00Z",
        "closedAt": None if closed_hour is None else f"2026-12-{created:02d}T{closed_hour:02d}:00:00Z",
    }


def main() -> None:
    pulls = [
        pull("apko-lock/nginx", "MERGED", merged=1),
        pull("apko-lock/redis", "MERGED", merged=3),
        pull("agent/issue-1-2", "MERGED", merged=20),
        pull("agent/issue-3-4", "CLOSED"),
        pull("agent/issue-5-6", "OPEN"),
        # A person's branch named like a bot branch is still a person's.
        pull("agent/by-hand", "MERGED", bot=False, merged=2),
        pull("apko-lock/old", "MERGED", created=1, merged=1),
    ]
    issues = [
        issue("main-failure", closed_hour=4),
        issue("main-failure", closed_hour=8),
        issue("main-failure"),
        issue("needs-owner"),
        issue("main-failure", created=1, closed_hour=1),
    ]
    body = render(pulls, issues, "2026-12-05")
    for expected in (
        "| agent | 3 | 1 | 1 | 20.0 |",
        "| apko-lock | 2 | 2 | 0 | 2.0 |",
        "| a person | 1 | 1 | 0 | 2.0 |",
        "opened by a bot: 75% (3 of 4)",
        # The open agent pull request has no outcome yet.
        "agent pull requests merged: 50% (1 of 2)",
        "3 opened, 2 closed, median 6.0 hours to close",
        "`needs-owner` issues: 1 opened",
    ):
        assert expected in body, (expected, body)
    # A bot branch under person/ is still a bot's.
    collision = render([pull("person/x", "MERGED", merged=1)], [], "2026-12-05")
    assert "| person | 1 | 1 | 0 | 1.0 |" in collision, collision
    assert "opened by a bot: 100% (1 of 1)" in collision, collision
    # Many bot prefixes cannot grow the dashboard body without bound.
    many = render([pull(f"{'p' * 200}{n}/x", "MERGED", merged=1) for n in range(30)], [], "2026-12-05")
    assert many.count("\n| p") == 20 and "Showing 20 of 30 openers" in many, many
    assert "opened by a bot: 100% (30 of 30)" in many and len(many) < 3000, len(many)
    empty = render([], [], "2026-12-05")
    assert "opened by a bot: n/a" in empty and "median n/a hours" in empty, empty


if __name__ == "__main__":
    main()
