#!/bin/bash
# Hand a pull request the maintenance agent failed to fix twice over to a person:
# close it, flag the issue needs-owner and say why, with both failing run links.
# With REASON, another cause (reviews the agent could not settle) is handed over the
# same way, with SECOND_RUN_URL as the one link.
#
# usage: REPOSITORY=owner/repo ISSUE=N PR_NUMBER=N FIRST_RUN_URL=URL SECOND_RUN_URL=URL escalate_agent_pr.sh
#        REPOSITORY=owner/repo ISSUE=N PR_NUMBER=N REASON=TEXT SECOND_RUN_URL=URL escalate_agent_pr.sh
set -euo pipefail

repository=${REPOSITORY:?REPOSITORY is required}
issue=${ISSUE:?ISSUE is required}
pr=${PR_NUMBER:?PR_NUMBER is required}
second=${SECOND_RUN_URL:?SECOND_RUN_URL is required}
if [[ -n "${REASON:-}" ]]; then
  reason=$REASON
  first=$second
  links="- Run: ${second}"
else
  reason="The agent could not get this to build in two attempts"
  first=${FIRST_RUN_URL:?FIRST_RUN_URL is required}
  links="- First failing run: ${first}
- Second failing run: ${second}"
fi

fail() {
  printf '%s\n' "$1" >&2
  exit 1
}

[[ "$repository" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || fail "REPOSITORY is not owner/repo"
[[ "$issue" =~ ^[1-9][0-9]*$ ]] || fail "ISSUE is not an issue number"
[[ "$pr" =~ ^[1-9][0-9]*$ ]] || fail "PR_NUMBER is not a pull request number"
[[ "$reason" != *$'\n'* ]] || fail "REASON is not one line"
for url in "$first" "$second"; do
  [[ "$url" =~ ^https://[^[:space:]]+$ ]] || fail "run links must be https URLs"
done

# Two failing workflows on one head both route here, and a rerun may follow a partial handoff.
# A merged pull request needs no owner. The handoff is finished only when the issue is labelled and
# the pull request is no longer open; otherwise do the steps that are still missing.
state=$(gh pr view "$pr" --repo "$repository" --json state --jq .state)
[[ "$state" != MERGED ]] || exit 0
labelled=$(gh issue view "$issue" --repo "$repository" --json labels --jq '[.labels[].name] | index("needs-owner") != null')
[[ "$labelled" == false || "$state" == OPEN ]] || exit 0

body="${reason}, so pull request #${pr} is closed and a person needs to take over #${issue}.

${links}"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
printf '%s\n' "$body" > "$work/comment.md"

[[ "$state" != OPEN ]] || gh pr close "$pr" --repo "$repository" --comment "$body"
gh issue edit "$issue" --repo "$repository" --add-label needs-owner
gh issue comment "$issue" --repo "$repository" --body-file "$work/comment.md"
