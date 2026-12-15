#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
# How to run:
#   REPOSITORY=owner/repo GH_TOKEN=... uv run scripts/track_blocked_findings.py PLAN_JSON
"""Give every blocked monitor finding an open blocked-upstream issue.

A blocked finding is one the monitor cannot route to a rebuild, a lock refresh or
a package revision. An issue tracks a root finding with a body line
`<!-- blocked: STREAM PACKAGE -->`, when a maintainer, the repository app or a
repository workflow wrote the issue. For every root finding that no issue tracks,
this opens one issue per package, or adds the missing lines to the one it opened
before, and starts the maintenance agent on a new issue so that each new blocker
gets either an image-local fix or a named upstream condition and a recheck date.
An issue this script opened closes once the monitor reports none of its findings.
Issues that people or the agent opened are read but never edited or closed.

A suppressed finding follows the roots of its build group, so it needs no line.
"""

from __future__ import annotations

import json
import os
import re
import sys
from dataclasses import dataclass
from datetime import UTC, date, datetime, timedelta
from pathlib import Path
from typing import Final

from main_failure_alerts import api, dispatch_agent, read_pages

LABEL: Final = "blocked-upstream"
TITLE: Final = "Blocked finding: "
OWN: Final = "github-actions[bot]"
MARKER: Final = re.compile(r"<!-- blocked: (\S+) (\S+) -->")
SUPPRESSED: Final = "remediation suppressed"
RECHECK: Final = timedelta(days=7)
TRUSTED_ASSOCIATIONS: Final = frozenset({"OWNER", "MEMBER", "COLLABORATOR"})
TRUSTED_BOTS: Final = frozenset({"tektum[bot]", OWN})


@dataclass(frozen=True)
class Action:
    kind: str  # create, append, close
    package: str
    issue: int | None = None
    body: str = ""


def markers(issue: dict) -> set[tuple[str, str]]:
    return set(MARKER.findall(issue.get("body") or ""))


def reason(finding: dict) -> str:
    required = finding.get("requiredFixedVersion")
    return finding["reason"] + (f"; required `{required}`" if required else "")


def table(findings: list[dict]) -> str:
    """One row per stream, then the marker lines that make the issue count as tracking."""
    streams: dict[str, list[dict]] = {}
    for finding in findings:
        streams.setdefault(finding["stream"], []).append(finding)
    rows = [
        f"| `{stream}` | {', '.join(sorted({item['advisory'] for item in items}))} | {reason(items[0])} |"
        for stream, items in sorted(streams.items())
    ]
    lines = [f"<!-- blocked: {stream} {findings[0]['package']} -->" for stream in sorted(streams)]
    return "\n".join(["| Stream | Advisories | Reason |", "|---|---|---|", *rows, "", *lines])


def new_body(package: str, findings: list[dict], today: date) -> str:
    return (
        f"<!-- recheck-after: {today + RECHECK} -->\n"
        f"The image monitor reports fixable findings in `{package}` that it cannot route to a rebuild, "
        "a lock refresh or a package revision. The maintenance agent was started on this issue to find "
        "an image-local fix or to name the upstream condition that unblocks it.\n\n"
        f"{table(findings)}\n\n"
        "This issue closes automatically once the monitor reports none of these findings.\n"
    )


def plan(blocked: list[dict], issues: list[dict], today: date) -> list[Action]:
    roots = [finding for finding in blocked if not finding["reason"].startswith(SUPPRESSED)]
    issues = [issue for issue in issues if "pull_request" not in issue]
    tracked = set().union(*(
        markers(issue) for issue in issues
        if issue.get("author_association") in TRUSTED_ASSOCIATIONS or issue["user"]["login"] in TRUSTED_BOTS
    ))
    own = {
        issue["title"].removeprefix(TITLE): issue for issue in issues
        if issue["user"]["login"] == OWN and issue["title"].startswith(TITLE)
    }
    missing: dict[str, list[dict]] = {}
    for finding in roots:
        if (finding["stream"], finding["package"]) not in tracked:
            missing.setdefault(finding["package"], []).append(finding)

    actions = []
    for package, findings in sorted(missing.items()):
        if package in own:
            body = f"{(own[package].get('body') or '').rstrip()}\n\nAdded {today}:\n\n{table(findings)}\n"
            actions.append(Action("append", package, own[package]["number"], body))
        else:
            actions.append(Action("create", package, body=new_body(package, findings, today)))
    current = {(finding["stream"], finding["package"]) for finding in roots}
    for package, issue in sorted(own.items()):
        lines = markers(issue)
        if package not in missing and lines and not lines & current:
            actions.append(Action("close", package, issue["number"]))
    return actions


def apply(actions: list[Action], repository: str) -> None:
    for action in actions:
        issue = f"repos/{repository}/issues/{action.issue}"
        if action.kind == "create":
            created = api(f"repos/{repository}/issues", "--method", "POST", "-f", f"title={TITLE}{action.package}",
                          "-f", f"body={action.body}", "-f", f"labels[]={LABEL}")
            dispatch_agent(repository, created.get("number") if isinstance(created, dict) else None)
        elif action.kind == "append":
            api(issue, "--method", "PATCH", "-f", f"body={action.body}")
        elif action.kind == "close":
            api(f"{issue}/comments", "--method", "POST", "-f",
                "body=The image monitor no longer reports any finding this issue tracks. Closing.")
            api(issue, "--method", "PATCH", "-f", "state=closed", "-f", "state_reason=completed")
        print(f"- {action.kind} `{TITLE}{action.package}`" + (f" (#{action.issue})" if action.issue else ""))


def main() -> None:
    repository = os.environ["REPOSITORY"]
    blocked = json.loads(Path(sys.argv[1]).read_text())["blocked"]
    if blocked and all(finding["reason"].startswith(SUPPRESSED) for finding in blocked):
        sys.exit("every blocked finding is suppressed by a root finding that the plan does not contain")
    pages = read_pages(f"repos/{repository}/issues?labels={LABEL}&state=open&per_page=100")
    apply(plan(blocked, [issue for page in pages for issue in page], datetime.now(UTC).date()), repository)


if __name__ == "__main__":
    main()
