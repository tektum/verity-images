#!/bin/bash
# Label every open blocked-upstream issue whose recheck date has passed, and start
# the maintenance agent on it. An issue sets the date with a body line
# `<!-- recheck-after: YYYY-MM-DD -->`.
set -euo pipefail

repository=${REPOSITORY:?REPOSITORY is required}
today=${TODAY:-$(date -u +%F)}

gh issue list --repo "$repository" --label blocked-upstream --state open --limit 1000 \
  --json number,body,labels |
  jq -r --arg today "$today" '
    .[] |
    select(all(.labels[]; .name != "recheck-due")) |
    select([.body | scan("<!-- recheck-after: (\\d{4}-\\d{2}-\\d{2}) -->")[0]] | any(. <= $today)) |
    .number' |
  while IFS= read -r number; do
    # A label added with GITHUB_TOKEN raises no event, so the agent is dispatched.
    # The label follows a successful dispatch, so a failed one is retried tomorrow.
    # A failed label write only means one repeat run tomorrow; it must not stop
    # the remaining issues.
    if gh workflow run agent.yaml --repo "$repository" --ref main -f "issue=${number}"; then
      gh issue edit "$number" --repo "$repository" --add-label recheck-due ||
        printf '::warning::could not label #%s recheck-due\n' "$number"
    else
      printf '::warning::could not dispatch the maintenance agent for #%s\n' "$number"
    fi
  done
