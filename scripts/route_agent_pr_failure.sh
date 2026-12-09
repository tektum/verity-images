#!/bin/bash
# Usage: REPOSITORY=owner/repo HEAD_BRANCH=... HEAD_SHA=... HEAD_REPOSITORY=... RUN_ID=... RUN_EVENT=...
#        CONCLUSION=... GITHUB_OUTPUT=file scripts/route_agent_pr_failure.sh
#
# Decides what a finished build of an agent pull request means. Read-only: it
# only calls gh to read. Writes `action` (skip, retry or escalate) to
# GITHUB_OUTPUT, and for retry or escalate also `issue`, `pr`, `first_run_url`
# and `second_run_url`. One bot commit means the agent has not retried yet
# (retry); two or more mean it has (escalate).
set -euo pipefail

: "${REPOSITORY:?}" "${HEAD_BRANCH:?}" "${HEAD_SHA:?}" "${HEAD_REPOSITORY:?}"
: "${RUN_ID:?}" "${RUN_EVENT:?}" "${CONCLUSION:?}" "${GITHUB_OUTPUT:?}"

skip() {
  printf 'action=skip\n' >> "$GITHUB_OUTPUT"
  printf 'skip: %s\n' "$1"
  exit 0
}

[[ "$HEAD_REPOSITORY" == "$REPOSITORY" ]] || skip "head repository $HEAD_REPOSITORY is not $REPOSITORY"
[[ "$RUN_EVENT" == pull_request ]] || skip "run event $RUN_EVENT is not pull_request"
[[ "$RUN_ID" =~ ^[1-9][0-9]*$ ]] || skip "run id is not a number"
[[ "$HEAD_BRANCH" =~ ^agent/issue-([1-9][0-9]*)-[0-9]+$ ]] || skip "branch $HEAD_BRANCH is not an agent branch"
issue=${BASH_REMATCH[1]}

# Every gh read lands in a variable first: a failed read aborts the script (set -e) instead of
# looking like "no match" and being skipped. Nothing here may run in a `||` or `if` condition,
# which would switch set -e off.
case "$CONCLUSION" in
  failure) ;;
  cancelled)
    # A job timeout concludes the whole run as cancelled, as does a newer push; only the
    # timeout is a failure worth a retry.
    jobs=$(gh api "repos/${REPOSITORY}/actions/runs/${RUN_ID}/jobs" --paginate \
      --jq '.jobs[] | select(.conclusion == "cancelled") | .id')
    timed_out=no
    while read -r job; do
      [[ -n "$job" ]] || continue
      annotations=$(gh api "repos/${REPOSITORY}/check-runs/${job}/annotations" --jq '.[].message')
      if [[ "$annotations" == *'exceeded the maximum execution time'* ]]; then
        timed_out=yes
      fi
    done <<< "$jobs"
    [[ "$timed_out" == yes ]] || skip "run was cancelled without a job timeout"
    ;;
  *) skip "conclusion $CONCLUSION is not a failure" ;;
esac

owner=${REPOSITORY%%/*}
pulls=$(gh api "repos/${REPOSITORY}/pulls?head=${owner}:${HEAD_BRANCH}&state=open" \
  --jq '.[0] | select(.) | [.number, .user.login, .head.sha, .head.repo.full_name, .html_url] | @tsv')
IFS=$'\t' read -r pr author pr_sha pr_repo pr_url <<< "$pulls" || true
[[ -n "${pr:-}" ]] || skip "no open pull request for $HEAD_BRANCH"
[[ "$author" == "tektum[bot]" ]] || skip "pull request #$pr is not authored by tektum[bot]"
[[ "$pr_repo" == "$REPOSITORY" ]] || skip "pull request #$pr head is not in $REPOSITORY"
[[ "$pr_sha" == "$HEAD_SHA" ]] || skip "run is for $HEAD_SHA but the pull request head is $pr_sha"

issue_ok=$(gh issue view "$issue" --repo "$REPOSITORY" --json state,labels --jq '
  .state == "OPEN" and any(.labels[]; .name == "main-failure" or .name == "blocked-upstream") and
  all(.labels[]; .name != "needs-owner")
')
[[ "$issue_ok" == true ]] || skip "issue #$issue is closed, not a maintenance issue, or already needs an owner"

shas=$(gh api "repos/${REPOSITORY}/pulls/${pr}/commits" --paginate \
  --jq '.[] | select((.parents | length) == 1 and .commit.author.email == "tektum[bot]@users.noreply.github.com") | .sha')
commits=()
if [[ -n "$shas" ]]; then
  mapfile -t commits <<< "$shas"
fi

case "${#commits[@]}" in
  0) skip "pull request #$pr has no agent commit" ;;
  1) action=retry ;;
  *) action=escalate ;;
esac

first_run_url=$pr_url
if [[ "$action" == escalate ]]; then
  # The first failure may be any watched workflow; a failure beats a cancellation.
  found=$(gh api "repos/${REPOSITORY}/actions/runs?head_sha=${commits[0]}&event=pull_request" --jq '
    [.workflow_runs[] | select(.name == "Build images" or .name == "Lint" or .name == "Build APK repository")] |
    (map(select(.conclusion == "failure")) + map(select(.conclusion == "cancelled"))) | .[0].html_url // empty')
  first_run_url=${found:-$pr_url}
fi

{
  printf 'action=%s\n' "$action"
  printf 'issue=%s\n' "$issue"
  printf 'pr=%s\n' "$pr"
  printf 'first_run_url=%s\n' "$first_run_url"
  printf 'second_run_url=https://github.com/%s/actions/runs/%s\n' "$REPOSITORY" "$RUN_ID"
} >> "$GITHUB_OUTPUT"
printf '%s: pull request #%s for issue #%s has %s agent commit(s)\n' "$action" "$pr" "$issue" "${#commits[@]}"
