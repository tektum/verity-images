#!/bin/bash
# Decide whether the maintenance agent may run on an issue, for every way a run starts.
#
# The issue must be open, not a pull request, not the image dashboard and not a `campaign` issue, which the campaign sweep
# works on. The agent reads its body, so its author must have write access, or be one of the
# repository's own bots, whose issue must also carry a maintenance label (main-failure,
# blocked-upstream, bot-pr-failure, pr-failure, campaign-task or code-scanning): a bot also writes dashboards that are no
# work for the agent. A dispatch (the daily sweep restarts every open main-failure issue) is
# checked the same way as an event. SENDER, set for an issue or comment event, is the person who
# opened or edited the issue or wrote the comment, and must have write access too.
# author_association is not used: it hides a maintainer whose org membership is private.
#
# usage: REPOSITORY=owner/repo ISSUE=N [SENDER=login] check_agent_issue.sh
set -euo pipefail

repository=${REPOSITORY:?REPOSITORY is required}
issue=${ISSUE:?ISSUE is required}
[[ "$issue" =~ ^[1-9][0-9]*$ ]] || { printf 'ISSUE is not a number\n' >&2; exit 1; }

info=$(gh api "repos/${repository}/issues/${issue}" --jq '
  [(.state == "open" and (.pull_request | not) and all(.labels[]; .name | IN("campaign", "image-dashboard") | not)),
   any(.labels[]; .name | IN("main-failure", "blocked-upstream", "bot-pr-failure", "pr-failure", "campaign-task", "code-scanning")),
   .user.login] | @tsv')
IFS=$'\t' read -r open maintenance author <<< "$info"
[[ "$open" == true ]] || { printf '#%s is not an open issue for the agent\n' "$issue" >&2; exit 1; }

writer() {
  local permission
  permission=$(gh api "repos/${repository}/collaborators/$1/permission" --jq .permission)
  [[ "$permission" == admin || "$permission" == maintain || "$permission" == write ]] ||
    { printf '%s has no write access\n' "$1" >&2; exit 1; }
}
if [[ "$author" == "github-actions[bot]" || "$author" == "tektum[bot]" ]]; then
  [[ "$maintenance" == true ]] || { printf '#%s is a bot issue without a maintenance label\n' "$issue" >&2; exit 1; }
else
  writer "$author"
fi
[[ -z "${SENDER:-}" ]] || writer "$SENDER"
