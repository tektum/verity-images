#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///

from __future__ import annotations

from datetime import date
from unittest.mock import patch

import track_blocked_findings as tracker

TODAY = date(2026, 12, 15)
UNSUPPORTED = "unsupported package type for Wolfi remediation"
SUPPRESSED = "remediation suppressed by another blocked finding in build input group"


def finding(stream: str, package: str, advisory: str = "GO-1", reason: str = UNSUPPORTED) -> dict:
    return {"stream": stream, "package": package, "advisory": advisory, "reason": reason}


def issue(number: int, body: str, login: str = "maintainer", association: str = "MEMBER",
          title: str = "Blocked upstream: something", **extra: object) -> dict:
    return {"number": number, "title": title, "body": body, "user": {"login": login},
            "author_association": association} | extra


def own(number: int, package: str, body: str) -> dict:
    return issue(number, body, tracker.OWN, "NONE", tracker.TITLE + package)


def kinds(actions: list[tracker.Action]) -> list[tuple[str, str, int | None]]:
    return [(action.kind, action.package, action.issue) for action in actions]


def test_untracked_roots_open_one_issue_per_package() -> None:
    blocked = [finding("act@0.2", "stdlib"), finding("act@0.2", "stdlib", "GO-2"), finding("amass@5.1", "stdlib"),
               finding("node@22", "tar", "GHSA-1"), finding("node@22-fips", "openssl", "CVE-2", SUPPRESSED)]
    actions = tracker.plan(blocked, [], TODAY)
    assert kinds(actions) == [("create", "stdlib", None), ("create", "tar", None)]
    body = actions[0].body
    assert body.startswith("<!-- recheck-after: 2026-12-22 -->\n")
    assert "| `act@0.2` | GO-1, GO-2 | " + UNSUPPORTED + " |" in body
    assert "<!-- blocked: act@0.2 stdlib -->\n<!-- blocked: amass@5.1 stdlib -->" in body
    # The new body tracks its own findings, and a suppressed finding never gets a line.
    assert tracker.plan(blocked, [own(1, "stdlib", body), own(2, "tar", actions[1].body)], TODAY) == []
    assert "openssl" not in body + actions[1].body


def test_who_may_track() -> None:
    blocked = [finding("node@22", "tar")]
    line = "<!-- blocked: node@22 tar -->"
    assert tracker.plan(blocked, [issue(1, line)], TODAY) == []
    assert tracker.plan(blocked, [issue(1, line, "tektum[bot]", "NONE")], TODAY) == []
    assert kinds(tracker.plan(blocked, [issue(1, line, "reporter", "NONE")], TODAY)) == [("create", "tar", None)]
    assert kinds(tracker.plan(blocked, [issue(1, line, pull_request={})], TODAY)) == [("create", "tar", None)]


def test_new_stream_is_added_to_the_issue_it_opened() -> None:
    blocked = [finding("act@0.2", "stdlib"), finding("amass@5.1", "stdlib")]
    existing = own(7, "stdlib", "agent notes\n<!-- blocked: act@0.2 stdlib -->\n")
    (action,) = tracker.plan(blocked, [existing], TODAY)
    assert (action.kind, action.issue) == ("append", 7)
    assert action.body.startswith("agent notes\n<!-- blocked: act@0.2 stdlib -->\n\nAdded 2026-12-15:\n")
    assert "<!-- blocked: amass@5.1 stdlib -->" in action.body and action.body.count("act@0.2") == 1
    # A person's issue with the same title is never edited: the finding gets its own issue.
    theirs = issue(8, "<!-- blocked: act@0.2 stdlib -->", title=tracker.TITLE + "stdlib")
    assert kinds(tracker.plan(blocked, [theirs], TODAY)) == [("create", "stdlib", None)]


def test_closes_only_its_own_resolved_issues() -> None:
    line = "<!-- blocked: act@0.2 stdlib -->"
    assert kinds(tracker.plan([], [own(7, "stdlib", line), issue(8, line)], TODAY)) == [("close", "stdlib", 7)]
    # Still reported, or stripped of its lines by an edit: it stays open.
    assert tracker.plan([finding("act@0.2", "stdlib")], [own(7, "stdlib", line)], TODAY) == []
    assert tracker.plan([], [own(7, "stdlib", "no lines left")], TODAY) == []


def test_apply_calls() -> None:
    calls: list[tuple[str, ...]] = []

    def api(*arguments: str) -> object:
        calls.append(arguments)
        return {"number": 9}

    actions = [tracker.Action("create", "tar", body="new"), tracker.Action("append", "stdlib", 7, "more"),
               tracker.Action("close", "perl", 8)]
    with patch.object(tracker, "api", api), patch.object(tracker, "dispatch_agent") as dispatch:
        tracker.apply(actions, "owner/repo")
    assert calls[0] == ("repos/owner/repo/issues", "--method", "POST", "-f", "title=Blocked finding: tar",
                        "-f", "body=new", "-f", "labels[]=blocked-upstream")
    assert calls[1] == ("repos/owner/repo/issues/7", "--method", "PATCH", "-f", "body=more")
    assert calls[3] == ("repos/owner/repo/issues/8", "--method", "PATCH", "-f", "state=closed",
                        "-f", "state_reason=completed")
    # Only a new issue starts the agent; an added stream waits for the recheck date.
    dispatch.assert_called_once_with("owner/repo", 9)


def main() -> None:
    test_untracked_roots_open_one_issue_per_package()
    test_who_may_track()
    test_new_stream_is_added_to_the_issue_it_opened()
    test_closes_only_its_own_resolved_issues()
    test_apply_calls()
    print("passed scripts/test_track_blocked_findings.py")


if __name__ == "__main__":
    main()
