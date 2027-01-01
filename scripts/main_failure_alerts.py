#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
# How to run:
#   REPOSITORY=owner/repo GH_TOKEN=... uv run scripts/main_failure_alerts.py
"""Keep one main-failure issue per image in step with trusted main builds.

The image outcome of a main Build run is read from its job conclusions, never from
the run conclusion: build-gate only warns on a partial main publication, so one
image can fail run after run while everything else publishes. An image fails a
run when any of its native-arm64 or publish jobs ends in anything but success,
including timed out jobs. A run that was aborted without starting any of an
image's jobs carries no evidence about that image: cancelled rows with zero
started steps are a runner-allocation abort, not a build failure. An issue opens
once an image has failed
THRESHOLD consecutive runs or has kept failing for longer than MAX_AGE, and closes
on the image's next successful main run. Pull request and merge queue runs never
count. The issue is the durable state: an open issue stays open until a success
is observed, so LOOKBACK only needs to cover MAX_AGE plus the schedule interval.

Every other workflow is judged the same way on its own trusted main runs (push,
schedule, workflow_dispatch and workflow_run; pull request and merge queue runs
never count) by run conclusion, and gets one "Main workflow failing" issue that
holds run links only. Cancelled and skipped runs carry no evidence.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import time
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Final

LABEL: Final = "main-failure"
THRESHOLD: Final = 3
MAX_AGE: Final = timedelta(hours=24)
LOOKBACK: Final = timedelta(hours=72)
MAIN_EVENTS: Final = frozenset({"push", "workflow_dispatch"})
WORKFLOW_EVENTS: Final = MAIN_EVENTS | {"schedule", "workflow_run"}
# build.yaml is judged per image above. agent.yaml, apko-lock-automerge.yaml,
# bot-pr-approve.yaml and security-floor-automerge.yaml run per issue or pull request
# (a workflow_run run reports head_branch main whatever triggered it), where a red run
# can be a policy refusal. monitor.yaml and apko-lock-refresh.yaml open their own
# issues (monitor_health_alerts.py, refresh_apko_locks.sh). catalog.yaml is the one
# workflow_run workflow left: its job only runs after a main Build.
SKIPPED_WORKFLOWS: Final = frozenset({
    "build.yaml", "agent.yaml", "apko-lock-automerge.yaml", "bot-pr-approve.yaml",
    "security-floor-automerge.yaml", "monitor.yaml", "apko-lock-refresh.yaml",
})
WORKFLOW_FAILURES: Final = frozenset({"failure", "timed_out", "startup_failure"})
IMAGE_TITLE: Final = "Main build failing: "
WORKFLOW_TITLE: Final = "Main workflow failing: "
# Matrix jobs keep GitHub's default name, "<job> (<values>)", whose values follow the
# matrix row's sorted keys. build_name sorts first, so it is the first value even when
# GitHub truncates the rest of the name. scripts/cancel_stalled_jobs.sh relies on the
# same job names.
IMAGE_JOB: Final = re.compile(r"^(?:native-arm64|publish / publish) \(([^,()]+)[,)]")
HISTORY_ROWS: Final = 10
GH_API: Final = str(Path(__file__).with_name("gh_api_backoff.sh"))


@dataclass(frozen=True)
class Outcome:
    image: str
    succeeded: bool
    completed_at: datetime
    run_id: int
    run_url: str
    event: str
    conclusions: tuple[str, ...]
    # The run was aborted (stall guard, concurrency cancel) before this image's
    # jobs started any step, so it is not evidence that the image fails to build.
    aborted: bool = False


@dataclass(frozen=True)
class Action:
    kind: str  # create, update, reopen, close
    image: str  # or a workflow name, with prefix WORKFLOW_TITLE
    issue: int | None = None
    body: str = ""
    prefix: str = IMAGE_TITLE


def timestamp(value: str) -> datetime:
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def main_runs(pages: list[dict], repository: str, events: frozenset[str] = MAIN_EVENTS) -> list[dict]:
    """Completed runs of this repository's main branch, newest first."""
    runs = []
    for page in pages:
        for run in page["workflow_runs"]:
            if (
                run["event"] in events
                and run["head_branch"] == "main"
                and run["status"] == "completed"
                and (run.get("head_repository") or {}).get("full_name") == repository
            ):
                runs.append(run)
    return sorted(runs, key=lambda run: (run["created_at"], run["id"]), reverse=True)


def run_outcomes(run: dict, jobs: list[dict]) -> list[Outcome]:
    """One outcome per image built by the run's latest attempt.

    An image whose jobs were all skipped or are not yet completed carries no
    evidence either way. Every other non-success conclusion is a failure, so a
    cancelled or timed out matrix leg never reads as a publication.
    """
    by_image: dict[str, list[dict]] = {}
    for job in jobs:
        match = IMAGE_JOB.match(job["name"])
        if match:
            by_image.setdefault(match.group(1).strip(), []).append(job)
    outcomes = []
    for image, image_jobs in sorted(by_image.items()):
        conclusions = tuple(sorted(str(job.get("conclusion")) for job in image_jobs))
        if any(job.get("status") != "completed" or not job.get("conclusion") for job in image_jobs):
            continue
        if set(conclusions) == {"skipped"}:
            continue
        # A leg whose own conclusion is cancelled and whose step list is present
        # but empty was stopped before it attempted the image, so it is not
        # evidence. A failed or timed-out leg is evidence whatever its steps look
        # like, and so is a cancelled leg whose steps the API omitted.
        steps_present = [job["steps"] for job in image_jobs if "steps" in job]
        if set(conclusions) == {"cancelled"} and steps_present and not any(steps_present):
            continue
        completed = max(timestamp(job.get("completed_at") or run["updated_at"]) for job in image_jobs)
        outcomes.append(
            Outcome(
                image=image,
                succeeded=set(conclusions) == {"success"},
                completed_at=completed,
                run_id=run["id"],
                run_url=run["html_url"],
                event=run["event"],
                conclusions=conclusions,
            )
        )
    return outcomes


def workflow_outcomes(runs: list[dict]) -> list[Outcome]:
    """One outcome per trusted main run of a workflow other than SKIPPED_WORKFLOWS, keyed by its name."""
    return [
        Outcome(
            image=run["name"],
            succeeded=run["conclusion"] == "success",
            completed_at=timestamp(run["updated_at"]),
            run_id=run["id"],
            run_url=run["html_url"],
            event=run["event"],
            conclusions=(run["conclusion"],),
        )
        for run in runs
        if Path(run["path"]).name not in SKIPPED_WORKFLOWS
        and (run["conclusion"] == "success" or run["conclusion"] in WORKFLOW_FAILURES)
    ]


def aborted_image_jobs(run: dict, jobs: list[dict]) -> set[str]:
    """Images a cancelled run listed but never started a step for.

    Per image, not per run: a cancelled run can start some matrix legs and
    cancel the rest, and only the unstarted ones are artefacts. A leg whose
    jobs carry any steps is real evidence and stays with run_outcomes.
    """
    if run.get("conclusion") != "cancelled":
        return set()
    by_image: dict[str, list[dict]] = {}
    for job in jobs:
        match = IMAGE_JOB.match(job["name"])
        if match:
            by_image.setdefault(match.group(1).strip(), []).append(job)
    return {
        image for image, image_jobs in by_image.items()
        if image_jobs and sum(len(job.get("steps") or []) for job in image_jobs) == 0
    }


def failure_streaks(outcomes: list[Outcome]) -> dict[str, list[Outcome] | None]:
    """Per image, the failures since its latest success, or None if its latest run succeeded."""
    by_image: dict[str, list[Outcome]] = {}
    for outcome in sorted(outcomes, key=lambda item: (item.completed_at, item.run_id)):
        by_image.setdefault(outcome.image, []).append(outcome)
    streaks: dict[str, list[Outcome] | None] = {}
    for image, history in by_image.items():
        if history[-1].succeeded:
            streaks[image] = None
            continue
        streak: list[Outcome] = []
        for outcome in reversed(history):
            if outcome.succeeded:
                break
            streak.append(outcome)
        streaks[image] = list(reversed(streak))
    return streaks


def alerting(streak: list[Outcome], now: datetime) -> bool:
    return len(streak) >= THRESHOLD or now - streak[0].completed_at > MAX_AGE


def title(image: str) -> str:
    return f"{IMAGE_TITLE}{image}"


def issue_body(image: str, streak: list[Outcome]) -> str:
    first = streak[0]
    lines = [
        f"<!-- verity-main-failure:{image} -->",
        f"`{image}` has failed {len(streak)} consecutive trusted main Build "
        f"run{'s' if len(streak) != 1 else ''} since "
        f"{first.completed_at.strftime('%Y-%m-%d %H:%M UTC')}.",
        "",
        "Its native-arm64 or publish job did not succeed, so the published image and "
        "catalog entry are stale. build-gate only warns on a partial main publication, "
        "so this does not fail the run on its own.",
        "",
        "| Run | Event | Completed | Job conclusions |",
        "|---|---|---|---|",
        *run_rows(streak),
        "",
        "This issue closes automatically after the next successful main build of this image.",
        "",
    ]
    return "\n".join(lines)


def workflow_issue_body(name: str, streak: list[Outcome]) -> str:
    first = streak[0]
    return "\n".join([
        f"<!-- verity-main-failure-workflow:{name} -->",
        f"The `{name}` workflow has failed {len(streak)} consecutive trusted main "
        f"run{'s' if len(streak) != 1 else ''} since {first.completed_at.strftime('%Y-%m-%d %H:%M UTC')}.",
        "",
        "| Run | Event | Completed | Conclusion |",
        "|---|---|---|---|",
        *run_rows(streak),
        "",
        "This issue closes automatically after the next successful main run of this workflow.",
        "",
    ])


def run_rows(streak: list[Outcome]) -> list[str]:
    rows = [
        f"| [{outcome.run_id}]({outcome.run_url}) | {outcome.event} | "
        f"{outcome.completed_at.strftime('%Y-%m-%d %H:%M UTC')} | {', '.join(outcome.conclusions)} |"
        for outcome in reversed(streak[-HISTORY_ROWS:])
    ]
    if len(streak) > HISTORY_ROWS:
        rows.append(f"\n{len(streak) - HISTORY_ROWS} older failed runs are not listed.")
    return rows


def image_issues(pages: list[list[dict]], prefix: str = IMAGE_TITLE) -> dict[str, dict]:
    """The issue that owns each title suffix: its open issue, else its newest closed one."""
    owners: dict[str, dict] = {}
    for page in pages:
        for issue in page:
            if "pull_request" in issue or not issue["title"].startswith(prefix):
                continue
            image = issue["title"].removeprefix(prefix)
            current = owners.get(image)
            rank = (issue["state"] == "open", issue["number"])
            if current is None or rank > (current["state"] == "open", current["number"]):
                owners[image] = issue
    return owners


def plan(streaks: dict[str, list[Outcome] | None], issues: dict[str, dict], now: datetime,
         prefix: str = IMAGE_TITLE) -> list[Action]:
    write_body = workflow_issue_body if prefix == WORKFLOW_TITLE else issue_body
    actions = []
    for image, streak in sorted(streaks.items()):
        issue = issues.get(image)
        if streak is None:
            if issue is not None and issue["state"] == "open":
                actions.append(Action("close", image, issue["number"], prefix=prefix))
            continue
        if not alerting(streak, now):
            continue
        body = write_body(image, streak)
        if issue is None:
            actions.append(Action("create", image, body=body, prefix=prefix))
        elif issue["state"] != "open":
            actions.append(Action("reopen", image, issue["number"], body, prefix))
        elif (issue.get("body") or "") != body:
            actions.append(Action("update", image, issue["number"], body, prefix))
    return actions


def recovery_comment(outcome: Outcome) -> str:
    return (
        f"Recovered: main run [{outcome.run_id}]({outcome.run_url}) succeeded "
        f"at {outcome.completed_at.strftime('%Y-%m-%d %H:%M UTC')}. Closing."
    )


def api(*arguments: str) -> object:
    result = subprocess.run([GH_API, *arguments], check=True, stdout=subprocess.PIPE, text=True, timeout=1800)
    return json.loads(result.stdout) if result.stdout.strip() else None


def read_pages(path: str, attempts: int = 3) -> list:
    """GET every page, retrying a transient failure. Writes are never retried."""
    for attempt in range(1, attempts + 1):
        try:
            return api("--paginate", "--slurp", path)
        except subprocess.CalledProcessError as error:
            # 75: gh_api_backoff.sh already waited out its rate-limit budget.
            if error.returncode == 75 or attempt == attempts:
                raise
            time.sleep(10)
    raise AssertionError("unreachable")


def dispatch_agent(repository: str, issue: object) -> bool:
    """Start the maintenance agent on an issue; an issue written with GITHUB_TOKEN raises no event.

    Best effort: a dispatch that fails, hangs, or cannot start is a warning, so the
    remaining alert actions still run. Returns whether the agent was started.
    """
    if not issue:
        return False
    try:
        failed = subprocess.run(
            ["gh", "workflow", "run", "agent.yaml", "--repo", repository, "--ref", "main", "-f", f"issue={issue}"],
            check=False,
            timeout=120,
        ).returncode != 0
    except (subprocess.TimeoutExpired, OSError):
        failed = True
    if failed:
        # stderr: a caller may send its stdout to the step summary, where a workflow command is lost.
        print(f"::warning::could not dispatch the maintenance agent for #{issue}", file=sys.stderr)
    return not failed


def apply(actions: list[Action], repository: str, latest: dict[str, Outcome]) -> None:
    for action in actions:
        if action.kind == "create":
            subprocess.run(
                ["gh", "label", "create", LABEL, "--repo", repository, "--force", "--color", "B60205",
                 "--description", "An image or workflow keeps failing on main"],
                check=True,
                timeout=120,
            )
            created = api(f"repos/{repository}/issues", "--method", "POST", "-f", f"title={action.prefix}{action.image}",
                          "-f", f"body={action.body}", "-f", f"labels[]={LABEL}")
            dispatch_agent(repository, created.get("number") if isinstance(created, dict) else None)
        elif action.kind in {"update", "reopen"}:
            api(f"repos/{repository}/issues/{action.issue}", "--method", "PATCH", "-f", "state=open",
                "-f", f"body={action.body}")
            # A daily update of a still-failing image does not start another run.
            if action.kind == "reopen":
                dispatch_agent(repository, action.issue)
        elif action.kind == "close-aborted":
            api(f"repos/{repository}/issues/{action.issue}/comments", "--method", "POST",
                "-f", "body=Closing: the only main build that listed this image was aborted before "
                "any of its jobs started (a runner-allocation cancel, not a build failure), so "
                "there is no failure evidence to track. Reopening happens automatically if a "
                "later trusted main build fails.")
            api(f"repos/{repository}/issues/{action.issue}", "--method", "PATCH", "-f", "state=closed",
                "-f", "state_reason=not_planned")
        elif action.kind == "close":
            api(f"repos/{repository}/issues/{action.issue}/comments", "--method", "POST",
                "-f", f"body={recovery_comment(latest[action.image])}")
            api(f"repos/{repository}/issues/{action.issue}", "--method", "PATCH", "-f", "state=closed",
                "-f", "state_reason=completed")
        print(f"{action.kind} {action.prefix}{action.image}" + (f" (#{action.issue})" if action.issue else ""))


def main() -> None:
    repository = os.environ["REPOSITORY"]
    now = datetime.now(UTC)
    since = (now - LOOKBACK).strftime("%Y-%m-%dT%H:%M:%SZ")
    pages = read_pages(f"repos/{repository}/actions/workflows/build.yaml/runs"
                       f"?branch=main&status=completed&created=%3E%3D{since}&per_page=100")
    outcomes = []
    aborted_images: set[str] = set()
    for run in main_runs(pages, repository):
        # GitHub needs 10 s, its own request limit, to list 73 jobs at once and then answers 502.
        jobs = read_pages(f"repos/{repository}/actions/runs/{run['id']}/jobs?filter=latest&per_page=30")
        flat = [job for page in jobs for job in page["jobs"]]
        results = run_outcomes(run, flat)
        aborted_images |= aborted_image_jobs(run, flat)
        outcomes += results
    streaks = failure_streaks(outcomes)
    latest = {outcome.image: outcome for outcome in sorted(outcomes, key=lambda item: (item.completed_at, item.run_id))}
    issue_pages = read_pages(f"repos/{repository}/issues?labels={LABEL}&state=all&per_page=100")
    issues = image_issues(issue_pages)
    actions = plan(streaks, issues, now)
    # An open issue that no surviving outcome supports, on an image the aborted
    # run never started, is an artefact of that abort: close it with the reason
    # instead of leaving a red issue for a build that was not attempted.
    for image in sorted(aborted_images):
        issue = issues.get(image)
        # Any surviving outcome for the image is handled by plan(): a failure
        # streak keeps the issue open, a success closes it with the recovery
        # comment. streaks holds the image in both cases, so membership, not
        # truthiness, is the test: streaks[image] is None when it recovered.
        if issue is None or issue["state"] != "open" or image in streaks:
            continue
        actions.append(Action("close-aborted", image, issue["number"]))
    failing = sorted(image for image, streak in streaks.items() if streak)
    print(f"{len(outcomes)} image outcomes from main runs since {since}; failing now: {', '.join(failing) or 'none'}")
    apply(actions, repository, latest)

    runs = main_runs(read_pages(f"repos/{repository}/actions/runs?branch=main&status=completed"
                                f"&created=%3E%3D{since}&exclude_pull_requests=true&per_page=100"),
                     repository, WORKFLOW_EVENTS)
    outcomes = workflow_outcomes(runs)
    streaks = failure_streaks(outcomes)
    latest = {outcome.image: outcome for outcome in sorted(outcomes, key=lambda item: (item.completed_at, item.run_id))}
    failing = sorted(name for name, streak in streaks.items() if streak)
    print(f"{len(outcomes)} workflow outcomes from main runs; failing now: {', '.join(failing) or 'none'}")
    apply(plan(streaks, image_issues(issue_pages, WORKFLOW_TITLE), now, WORKFLOW_TITLE), repository, latest)


if __name__ == "__main__":
    main()
