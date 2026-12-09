#!/bin/bash
# Hand a pull request the maintenance agent failed to fix twice over to a person:
# close it, flag the issue needs-owner and say why, with both failing run links.
#
# usage: REPOSITORY=owner/repo ISSUE=N PR_NUMBER=N FIRST_RUN_URL=URL SECOND_RUN_URL=URL escalate_agent_pr.sh
set -euo pipefail

repository=${REPOSITORY:?REPOSITORY is required}
issue=${ISSUE:?ISSUE is required}
pr=${PR_NUMBER:?PR_NUMBER is required}
first=${FIRST_RUN_URL:?FIRST_RUN_URL is required}
second=${SECOND_RUN_URL:?SECOND_RUN_URL is required}

fail() {
  printf '%s\n' "$1" >&2
  exit 1
}

[[ "$repository" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || fail "REPOSITORY is not owner/repo"
[[ "$issue" =~ ^[1-9][0-9]*$ ]] || fail "ISSUE is not an issue number"
[[ "$pr" =~ ^[1-9][0-9]*$ ]] || fail "PR_NUMBER is not a pull request number"
for url in "$first" "$second"; do
  [[ "$url" =~ ^https://[^[:space:]]+$ ]] || fail "run links must be https URLs"
done

# Two failing workflows on one head both route here, and a rerun may follow a partial handoff:
# the issue label marks a finished handoff, so a closed pull request alone does not end the work.
labelled=$(gh issue view "$issue" --repo "$repository" --json labels --jq '[.labels[].name] | index("needs-owner") != null')
[[ "$labelled" == false ]] || exit 0
state=$(gh pr view "$pr" --repo "$repository" --json state --jq .state)

body="The agent could not get this to build in two attempts, so pull request #${pr} is closed and a person needs to take over #${issue}.

- First failing run: ${first}
- Second failing run: ${second}"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
printf '%s\n' "$body" > "$work/comment.md"

[[ "$state" != OPEN ]] || gh pr close "$pr" --repo "$repository" --comment "$body"
gh issue edit "$issue" --repo "$repository" --add-label needs-owner
gh issue comment "$issue" --repo "$repository" --body-file "$work/comment.md"
