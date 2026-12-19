#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
"""Run campaigns: one change, already merged for one image, applied to many.

A campaign is an open issue labelled `campaign`, written by a person with write
access. Its body has one `Exemplar: #N` line naming a merged pull request and a
checklist of image directories:

    Exemplar: #5123
    - [ ] images/nginx
    - [ ] patched/redis

Each sweep, with no model in it:
  - opens one `campaign-task` issue per unchecked image that has none, and starts
    the maintenance agent on it, at most MAX_DISPATCH per sweep;
  - closes a task and ticks its box when the agent's pull request merged, or the
    agent answered that the image already has the change;
  - hands a task that is still open after three days to an owner;
  - pauses a campaign with three tasks waiting for an owner, so a bad exemplar
    cannot fan out. Closing a task by hand decides it: its box is ticked;
  - closes the campaign when every box is ticked.

usage: REPOSITORY=owner/repo [MAX_DISPATCH=5] [OWNER=login] campaign_sweep.py
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
EXEMPLAR = re.compile(r"^Exemplar: #([1-9][0-9]*)\s*$", re.M)
BOX = re.compile(r"^- \[([ x])\] ((?:images|patched)/[a-z0-9][a-z0-9._-]*(?:/[a-z0-9][a-z0-9._-]*)?)[ \t]*$", re.M)
MARKER = re.compile(r"<!-- campaign: ([0-9]+) image: (\S+) -->")
OUTCOME = re.compile(r"<!-- agent-outcome: ([a-z]+) -->")
PULL = re.compile(r"^Pull request: https://github\.com/[^/\s]+/[^/\s]+/pull/([0-9]+)\s*$", re.M)
STUCK_LIMIT = 3
OVERDUE_SECONDS = 3 * 24 * 3600


def agent_answer(comments: list[dict]) -> tuple[str | None, int | None]:
    """The agent's last outcome on a task and the last pull request it opened."""
    bodies = [c["body"] or "" for c in comments if c["user"]["login"] == "tektum[bot]"]
    outcomes = [marks[-1] for body in bodies if (marks := OUTCOME.findall(body))]
    pulls = [int(number) for body in bodies for number in PULL.findall(body)]
    return (outcomes[-1] if outcomes else None), (pulls[-1] if pulls else None)


def task_status(task: dict, outcome: str | None, pull: int | None, merged: bool, now: float) -> str:
    """done, stuck (waits for an owner), overdue (goes to an owner now) or open."""
    if task["state"] == "closed" or merged:
        return "done"
    if any(label["name"] == "needs-owner" for label in task["labels"]):
        return "stuck"
    # `pending` without a pull request: the image already has the change.
    if outcome == "pending" and pull is None:
        return "done"
    created = datetime.fromisoformat(task["created_at"].replace("Z", "+00:00")).timestamp()
    return "overdue" if now - created > OVERDUE_SECONDS else "open"


def plan(body: str, tasks: dict[str, str], budget: int) -> tuple[str, list[str], bool, bool]:
    """New body, images that get a task, whether the campaign pauses, whether it is finished."""
    new_body = BOX.sub(
        lambda box: f"- [x] {box[2]}" if tasks.get(box[2]) == "done" else box[0], body
    )
    unchecked = [image for mark, image in BOX.findall(new_body) if mark == " "]
    paused = sum(status in ("stuck", "overdue") for status in tasks.values()) >= STUCK_LIMIT
    start = [] if paused else [image for image in unchecked if image not in tasks][:budget]
    return new_body, start, paused, bool(BOX.search(new_body)) and not unchecked


def gh(*arguments: str, stdin: str | None = None) -> str:
    result = subprocess.run(
        ["gh", *arguments], check=True, stdout=subprocess.PIPE, text=True, input=stdin, timeout=300
    )
    return result.stdout.strip()


def pages(path: str) -> list[dict]:
    return [item for page in json.loads(gh("api", "--paginate", "--slurp", path)) for item in page]


def main() -> None:
    repository = os.environ["REPOSITORY"]
    budget = int(os.environ.get("MAX_DISPATCH", "5"))
    owner = ["--add-assignee", os.environ["OWNER"]] if os.environ.get("OWNER") else []
    now = time.time()
    api = f"repos/{repository}"
    failed = False

    def to_owner(number: int, reason: str) -> None:
        _ = gh("issue", "edit", str(number), "--repo", repository, "--add-label", "needs-owner", *owner)
        _ = gh("issue", "comment", str(number), "--repo", repository, "--body", reason)

    all_tasks = pages(f"{api}/issues?state=all&labels=campaign-task&per_page=100")
    for campaign in pages(f"{api}/issues?state=open&labels=campaign&per_page=100"):
        number, body = campaign["number"], campaign["body"] or ""
        exemplar = EXEMPLAR.findall(body)
        images = [image for _, image in BOX.findall(body)]
        permission = json.loads(gh("api", f"{api}/collaborators/{campaign['user']['login']}/permission"))
        problem = (
            "its author has no write access" if permission["permission"] not in ("admin", "maintain", "write")
            else "it needs exactly one `Exemplar: #N` line" if len(exemplar) != 1
            else "it has no image checklist" if not images
            else f"{missing[0]} is not an image directory"
            if (missing := [image for image in images if not (ROOT / image).is_dir()])
            else "its exemplar is not a merged pull request"
            if not json.loads(gh("api", f"{api}/pulls/{exemplar[0]}")).get("merged")
            else ""
        )
        if problem:
            print(f"::error::campaign #{number} is skipped: {problem}", file=sys.stderr)
            failed = True
            continue

        statuses: dict[str, str] = {}
        for task in all_tasks:
            marker = MARKER.search(task["body"] or "")
            if not marker or int(marker[1]) != number:
                continue
            outcome, pull, merged = None, None, False
            if task["state"] == "open":
                outcome, pull = agent_answer(pages(f"{api}/issues/{task['number']}/comments?per_page=100"))
                merged = bool(pull and json.loads(gh("api", f"{api}/pulls/{pull}")).get("merged"))
            status = statuses[marker[2]] = task_status(task, outcome, pull, merged, now)
            if status == "done" and task["state"] == "open":
                _ = gh("issue", "close", str(task["number"]), "--repo", repository,
                       "--comment", f"Done for campaign #{number}.")
            elif status == "overdue":
                to_owner(task["number"], "This campaign task is still open after three days. An owner takes it from here.")

        new_body, start, paused, finished = plan(body, statuses, budget)
        if new_body != body:
            _ = gh("issue", "edit", str(number), "--repo", repository, "--body-file", "-", stdin=new_body)
        if finished:
            _ = gh("issue", "close", str(number), "--repo", repository, "--comment", "Every image is done.")
        elif paused and all(label["name"] != "needs-owner" for label in campaign["labels"]):
            to_owner(number, f"Paused: {STUCK_LIMIT} or more tasks wait for an owner. Close a task to decide it; "
                             "new tasks start again once fewer than that are waiting.")
        for image in start:
            url = gh(
                "issue", "create", "--repo", repository, "--label", "campaign-task",
                "--title", f"Campaign #{number}: {image}",
                "--body", f"Apply the change of merged pull request #{exemplar[0]} to `{image}`, "
                          f"for campaign #{number}.\n\n<!-- campaign: {number} image: {image} -->\n",
            )
            # An issue written with GITHUB_TOKEN raises no event, so the agent is started here.
            _ = gh("workflow", "run", "agent.yaml", "--repo", repository, "--ref", "main",
                   "-f", f"issue={url.rsplit('/', 1)[1]}")
            print(f"campaign #{number}: started {image} as {url}")
        budget -= len(start)
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
