#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
# Prints the "Factory" section of the Image Dashboard: how much of the
# maintenance ran without a person, from pull requests and issues opened since
# a date.
#
# How to run:
#   gh pr list --state all --limit 5000 --json author,headRefName,state,createdAt,mergedAt > prs.json
#   gh issue list --state all --limit 5000 --json labels,createdAt,closedAt > issues.json
#   gh api --paginate --slurp 'repos/OWNER/REPO/issues/comments?since=2026-11-19T00:00:00Z&per_page=100' > comments.json
#   uv run scripts/factory_metrics.py prs.json issues.json comments.json 2026-11-19

from __future__ import annotations

import json
import re
import sys
from collections import Counter, defaultdict
from datetime import datetime
from pathlib import Path
from statistics import median

# A git ref cannot contain a space, so no bot branch prefix collides with this.
PERSON = "a person"
# The section is appended to a dashboard body of up to 60 KiB, under GitHub's
# 65536 character limit, so the table is bounded.
ROWS = 20
ROOT = Path(__file__).resolve().parents[1]
OUTCOMES = ("fix", "blocked", "owner", "pending", "rebuild")
# publish_agent_outcome.sh writes the marker after the model's text, so the last one counts.
OUTCOME = re.compile(r"<!-- agent-outcome: ([a-z]+) -->")
SCOPE = re.compile(r"[a-z]+\(([^)]+)\)")


def person_class(title: str) -> str:
    scope = SCOPE.match(title)
    name = scope.group(1) if scope else ""
    if not any((ROOT / track / name).is_dir() for track in ("images", "patched") if name):
        return "factory"
    return "new image" if title.startswith("feat(") else "image maintenance"


def hours(start: str, end: str) -> float:
    return (datetime.fromisoformat(end) - datetime.fromisoformat(start)).total_seconds() / 3600


def middle(values: list[float]) -> str:
    return f"{median(values):.1f}" if values else "n/a"


def share(part: int, whole: int) -> str:
    return f"{100 * part / whole:.0f}% ({part} of {whole})" if whole else "n/a"


def render(pulls: list[dict], issues: list[dict], comments: list[dict], since: str) -> str:
    # A bot's branch prefix names the automation that opened the pull request.
    sources: dict[str, list[dict]] = defaultdict(list)
    for pull in pulls:
        if pull["createdAt"] >= since:
            bot = pull["author"]["is_bot"]
            sources[pull["headRefName"].split("/")[0] if bot else PERSON].append(pull)
    lines = [
        "## Factory",
        "",
        f"Pull requests and issues opened since {since}.",
        "",
        "| Opened by | Opened | Merged | Closed unmerged | Median hours to merge |",
        "| --- | ---: | ---: | ---: | ---: |",
    ]
    ranked = sorted(sources.items(), key=lambda item: (-len(item[1]), item[0]))
    for source, opened in ranked[:ROWS]:
        merged = [hours(pull["createdAt"], pull["mergedAt"]) for pull in opened if pull["mergedAt"]]
        closed = sum(pull["state"] == "CLOSED" for pull in opened)
        lines.append(
            f"| {source[:40]} | {len(opened)} | {len(merged)} | {closed} | {middle(merged)} |"
        )
    if len(ranked) > ROWS:
        lines += ["", f"Showing {ROWS} of {len(ranked)} openers; the totals below count all of them."]

    def merged_count(names: list[str]) -> int:
        return sum(bool(pull["mergedAt"]) for name in names for pull in sources[name])

    bots = [name for name in sources if name != PERSON]
    agent_merged = merged_count(["agent"])
    agent_settled = sum(pull["state"] != "OPEN" for pull in sources["agent"])

    def labelled(label: str) -> list[dict]:
        return [
            issue
            for issue in issues
            if issue["createdAt"] >= since
            and any(item["name"] == label for item in issue["labels"])
        ]

    outcomes = Counter(
        marks[-1]
        for comment in comments
        if comment["created_at"] >= since
        and comment["user"]["login"] == "tektum[bot]"
        and (marks := OUTCOME.findall(comment["body"] or ""))
    )
    classes = Counter(person_class(pull["title"]) for pull in sources[PERSON] if pull["mergedAt"])
    failures = labelled("main-failure")
    closed_failures = [
        hours(issue["createdAt"], issue["closedAt"]) for issue in failures if issue["closedAt"]
    ]
    lines += [
        "",
        f"- Merged pull requests opened by a bot: {share(merged_count(bots), merged_count([*bots, PERSON]))}",
        f"- Maintenance agent pull requests merged: {share(agent_merged, agent_settled)}",
        "- Maintenance agent outcomes: "
        + ", ".join(f"{name} {outcomes[name]}" for name in OUTCOMES),
        "- Merged pull requests opened by a person: "
        + ", ".join(
            f"{name} {classes[name]}" for name in ("image maintenance", "new image", "factory")
        ),
        (
            f"- `main-failure` issues: {len(failures)} opened, {len(closed_failures)} closed, "
            f"median {middle(closed_failures)} hours to close"
        ),
        f"- `needs-owner` issues: {len(labelled('needs-owner'))} opened",
    ]
    return "\n".join(lines) + "\n"


def main() -> None:
    if len(sys.argv) != 5:
        raise SystemExit("usage: factory_metrics.py PULLS_JSON ISSUES_JSON COMMENTS_JSON SINCE")
    pulls, issues, pages = (
        json.loads(Path(path).read_text(encoding="utf-8")) for path in sys.argv[1:4]
    )
    # `gh api --paginate --slurp` writes one array per page.
    comments = [comment for page in pages for comment in page]
    _ = sys.stdout.write(render(pulls, issues, comments, sys.argv[4]))


if __name__ == "__main__":
    main()
