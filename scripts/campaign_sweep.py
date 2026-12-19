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
  - closes a task and ticks its box when the agent's pull request for that task
    merged and changed only that image;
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


def agent_pull(comments: list[dict]) -> int | None:
    """The last pull request the agent opened for a task.

    The publisher writes `Pull request:` after the outcome marker and the model
    writes only before it, so text ahead of the final marker is not trusted.
    """
    pulls = [
        int(number)
        for comment in comments
        if comment["user"]["login"] == "tektum[bot]"
        for number in PULL.findall(OUTCOME.split(comment["body"] or "")[-1])
        if OUTCOME.search(comment["body"] or "")
    ]
    return pulls[-1] if pulls else None


def fixes(pull: dict, files: list[dict], task: int, image: str) -> bool:
    """Whether a pull request is this task's fix, merged to main: the agent's branch, only this image."""
    return (
        bool(pull.get("merged"))
        and pull["base"]["ref"] == "main"
        and pull["head"]["ref"].startswith(f"agent/issue-{task}-")
        and bool(files)
        and all(file["filename"].startswith(f"{image}/") for file in files)
    )


def task_status(task: dict, merged: bool, now: float) -> str:
    """done, stuck (waits for an owner), overdue (goes to an owner now) or open."""
    if task["state"] == "closed" or merged:
        return "done"
    if any(label["name"] == "needs-owner" for label in task["labels"]):
        return "stuck"
    created = datetime.fromisoformat(task["created_at"].replace("Z", "+00:00")).timestamp()
    return "overdue" if now - created > OVERDUE_SECONDS else "open"


def plan(body: str, tasks: dict[str, str], budget: int) -> tuple[str, list[str], bool, bool]:
    """New body, images that get a task, whether the campaign pauses, whether it is finished."""
    new_body = BOX.sub(
        lambda box: f"- [x] {box[2]}" if tasks.get(box[2]) == "done" else box[0], body
    )
    # A line listed twice is one image.
    unchecked = list(dict.fromkeys(image for mark, image in BOX.findall(new_body) if mark == " "))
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

    def pull_request(number: str | int) -> dict:
        # A number that is an issue, or does not exist, is no pull request.
        try:
            return json.loads(gh("api", f"{api}/pulls/{number}"))
        except subprocess.CalledProcessError:
            return {}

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
            if not pull_request(exemplar[0]).get("merged")
            else ""
        )
        if problem:
            print(f"::error::campaign #{number} is skipped: {problem}", file=sys.stderr)
            failed = True
            continue

        statuses: dict[str, str] = {}
        for task in all_tasks:
            marker = MARKER.search(task["body"] or "")
            # Only a task this sweep opened counts: anyone can open a look-alike issue.
            if not marker or int(marker[1]) != number or task["user"]["login"] != "github-actions[bot]":
                continue
            merged = False
            if task["state"] == "open" and (
                pull := agent_pull(pages(f"{api}/issues/{task['number']}/comments?per_page=100"))
            ):
                merged = fixes(
                    pull_request(pull), pages(f"{api}/pulls/{pull}/files?per_page=100"),
                    task["number"], marker[2],
                )
            status = statuses[marker[2]] = task_status(task, merged, now)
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
            task_number = url.rsplit("/", 1)[1]
            try:
                _ = gh("workflow", "run", "agent.yaml", "--repo", repository, "--ref", "main",
                       "-f", f"issue={task_number}")
            except subprocess.CalledProcessError:
                to_owner(int(task_number), "The agent could not be started on this task. An owner takes it from here.")
                failed = True
            print(f"campaign #{number}: started {image} as {url}")
        budget -= len(start)
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
