#!/bin/bash
# Label every open blocked-upstream issue whose recheck date has passed.
# An issue sets the date with a body line `<!-- recheck-after: YYYY-MM-DD -->`.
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
    gh issue edit "$number" --repo "$repository" --add-label recheck-due
  done
