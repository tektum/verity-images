#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
# How to run:
#   REPOSITORY=owner/repo GH_TOKEN=... uv run scripts/code_scanning_alerts.py
"""Keep one code-scanning issue per open CodeQL alert on main.

Grype alerts belong to the monitor and are ignored. The issue holds the alert
number, rule id, severity, location and link only, never the alert message. It
opens (or reopens) with an agent run and closes once the alert is no longer open,
that is fixed or dismissed.
"""

from __future__ import annotations

import os
import subprocess

from main_failure_alerts import Action, api, dispatch_agent, image_issues, read_pages

LABEL = "code-scanning"
TITLE = "Code scanning alert #"
TOOL = "CodeQL"


def issue_body(alert: dict) -> str:
    rule = alert["rule"]
    location = alert["most_recent_instance"]["location"]
    return "\n".join([
        f"<!-- verity-code-scanning:{alert['number']} -->",
        f"- Alert: [#{alert['number']}]({alert['html_url']})",
        f"- Rule: `{rule['id']}`",
        f"- Severity: {rule.get('security_severity_level') or rule.get('severity')}",
        f"- Location: `{location['path']}:{location['start_line']}`",
        "",
        "This issue closes automatically when the alert is fixed or dismissed.",
        "",
    ])


def plan(alerts: list[dict], issues: dict[str, dict]) -> list[Action]:
    open_alerts = {str(alert["number"]): alert for alert in alerts if alert["tool"]["name"] == TOOL}
    actions = []
    for number, alert in sorted(open_alerts.items()):
        issue = issues.get(number)
        body = issue_body(alert)
        if issue is None:
            actions.append(Action("create", number, body=body, prefix=TITLE))
        elif issue["state"] != "open":
            actions.append(Action("reopen", number, issue["number"], body, TITLE))
        elif (issue.get("body") or "") != body:
            actions.append(Action("update", number, issue["number"], body, TITLE))
    for number, issue in sorted(issues.items()):
        if issue["state"] == "open" and number not in open_alerts:
            actions.append(Action("close", number, issue["number"], prefix=TITLE))
    return actions


def apply(actions: list[Action], repository: str) -> None:
    for action in actions:
        if action.kind == "create":
            subprocess.run(
                ["gh", "label", "create", LABEL, "--repo", repository, "--force", "--color", "D93F0B",
                 "--description", "An open CodeQL code scanning alert on main"],
                check=True,
                timeout=120,
            )
            created = api(f"repos/{repository}/issues", "--method", "POST", "-f", f"title={TITLE}{action.image}",
                          "-f", f"body={action.body}", "-f", f"labels[]={LABEL}")
            dispatch_agent(repository, created.get("number") if isinstance(created, dict) else None)
        elif action.kind in {"update", "reopen"}:
            api(f"repos/{repository}/issues/{action.issue}", "--method", "PATCH", "-f", "state=open",
                "-f", f"body={action.body}")
            if action.kind == "reopen":
                dispatch_agent(repository, action.issue)
        elif action.kind == "close":
            api(f"repos/{repository}/issues/{action.issue}/comments", "--method", "POST",
                "-f", f"body=Code scanning alert #{action.image} is no longer open (fixed or dismissed). Closing.")
            api(f"repos/{repository}/issues/{action.issue}", "--method", "PATCH", "-f", "state=closed",
                "-f", "state_reason=completed")
        print(f"{action.kind} {TITLE}{action.image}" + (f" (#{action.issue})" if action.issue else ""))


def main() -> None:
    repository = os.environ["REPOSITORY"]
    pages = read_pages(f"repos/{repository}/code-scanning/alerts?state=open&tool_name={TOOL}"
                       "&ref=refs/heads/main&per_page=100")
    issues = image_issues(read_pages(f"repos/{repository}/issues?labels={LABEL}&state=all&per_page=100"), TITLE)
    apply(plan([alert for page in pages for alert in page], issues), repository)


if __name__ == "__main__":
    main()
