#!/bin/bash
# Decide whether the maintenance agent may run on an issue, for every way a run starts.
#
# The issue must be an open maintenance issue (main-failure, blocked-upstream, bot-pr-failure or
# campaign-task).
# The agent reads its body, so its author must be one of the repository's own bots or have write
# access: a dispatch (the daily sweep restarts every open main-failure issue) is checked the same
# way as an issue event. SENDER, set for an issue event, is the person who opened or edited the
# issue and must have write access too. author_association is not used: it hides a maintainer
# whose org membership is private.
#
# usage: REPOSITORY=owner/repo ISSUE=N [SENDER=login] check_agent_issue.sh
set -euo pipefail

repository=${REPOSITORY:?REPOSITORY is required}
issue=${ISSUE:?ISSUE is required}
[[ "$issue" =~ ^[1-9][0-9]*$ ]] || { printf 'ISSUE is not a number\n' >&2; exit 1; }

info=$(gh api "repos/${repository}/issues/${issue}" --jq '
  [(.state == "open" and (.pull_request | not) and
    any(.labels[]; .name | IN("main-failure", "blocked-upstream", "bot-pr-failure", "campaign-task"))),
   .user.login] | @tsv')
IFS=$'\t' read -r maintenance author <<< "$info"
[[ "$maintenance" == true ]] || { printf '#%s is not an open maintenance issue\n' "$issue" >&2; exit 1; }

writer() {
  local permission
  permission=$(gh api "repos/${repository}/collaborators/$1/permission" --jq .permission)
  [[ "$permission" == admin || "$permission" == maintain || "$permission" == write ]] ||
    { printf '%s has no write access\n' "$1" >&2; exit 1; }
}
[[ "$author" == "github-actions[bot]" || "$author" == "tektum[bot]" ]] || writer "$author"
[[ -z "${SENDER:-}" ]] || writer "$SENDER"
