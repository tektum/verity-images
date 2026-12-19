#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
# How to run:
#   uv run scripts/test_campaign_sweep.py

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from campaign_sweep import EXEMPLAR, agent_answer, plan, task_status  # noqa: E402

NOW = 1_800_000_000.0  # 2027-01-15T08:00:00Z
BODY = """Raise the TLS floor.

Exemplar: #50
- [ ] images/a
- [x] images/b
- [ ] patched/c
- [ ] images/d/1.2
- [ ] images/../../etc
"""


def task(*, state: str = "open", labels: tuple[str, ...] = (), created: str = "2027-01-14T08:00:00Z") -> dict:
    return {"state": state, "labels": [{"name": name} for name in labels], "created_at": created}


def comment(body: str, login: str = "tektum[bot]") -> dict:
    return {"body": body, "user": {"login": login}}


def main() -> None:
    assert EXEMPLAR.findall(BODY) == ["50"]

    # Only the agent's own comments count, and the last one wins.
    answer = agent_answer([
        comment("Pull request: https://github.com/o/r/pull/9\n<!-- agent-outcome: fix -->", "someone"),
        comment("Fixed.\n<!-- agent-outcome: fix -->\n\nPull request: https://github.com/o/r/pull/7\n"),
        comment("Still open.\n<!-- agent-outcome: pending -->"),
    ])
    assert answer == ("pending", 7), answer
    assert agent_answer([]) == (None, None)

    assert task_status(task(), "fix", 7, True, NOW) == "done"
    assert task_status(task(state="closed"), None, None, False, NOW) == "done"
    # The image already has the change. With a pull request open, pending only means "wait".
    assert task_status(task(), "pending", None, False, NOW) == "done"
    assert task_status(task(), "pending", 7, False, NOW) == "open"
    assert task_status(task(labels=("needs-owner",)), "owner", None, False, NOW) == "stuck"
    assert task_status(task(), None, None, False, NOW) == "open"
    assert task_status(task(created="2027-01-11T08:00:00Z"), "fix", 7, False, NOW) == "overdue"

    # A done task ticks its box; images without a task start, within the budget.
    # A path that is not an image directory is not a checklist item at all.
    body, start, paused, finished = plan(BODY, {"images/a": "done", "patched/c": "open"}, 5)
    assert "- [x] images/a\n" in body and "- [ ] patched/c\n" in body, body
    assert (start, paused, finished) == (["images/d/1.2"], False, False), (start, paused, finished)
    assert plan(BODY, {}, 2)[1] == ["images/a", "patched/c"]
    assert plan(BODY, {}, 0)[1] == []

    # Three tasks waiting for an owner pause the campaign: nothing new starts.
    stuck = {"images/a": "stuck", "patched/c": "overdue", "images/b": "stuck"}
    assert plan(BODY, stuck, 5)[1:] == ([], True, False)
    assert plan(BODY, {"images/a": "stuck", "patched/c": "stuck"}, 5)[1:] == (["images/d/1.2"], False, False)

    # Finished only when every box is ticked; a body without boxes never finishes.
    done = dict.fromkeys(("images/a", "patched/c", "images/d/1.2"), "done")
    assert plan(BODY, done, 5)[1:] == ([], False, True)
    assert plan("Exemplar: #50\n", {}, 5)[1:] == ([], False, False)


if __name__ == "__main__":
    main()
