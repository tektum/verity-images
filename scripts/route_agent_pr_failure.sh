#!/bin/bash
# Usage: REPOSITORY=owner/repo HEAD_BRANCH=... HEAD_SHA=... HEAD_REPOSITORY=... RUN_ID=... RUN_EVENT=...
#        CONCLUSION=... WORKFLOW_ID=... GITHUB_OUTPUT=file scripts/route_agent_pr_failure.sh
#
# Decides what a finished build of an agent pull request means. Read-only: it
# only calls gh to read. Writes `action` (skip, retry or escalate) to
# GITHUB_OUTPUT, and for retry or escalate also `issue`, `pr`, `first_run_url`
# and `second_run_url`. One bot commit means the agent has not retried yet
# (retry); two or more mean it has (escalate). A review revision's commit (trailer
# `Agent-Review: true`) is not a build attempt and does not count.
set -euo pipefail

: "${REPOSITORY:?}" "${HEAD_BRANCH:?}" "${HEAD_SHA:?}" "${HEAD_REPOSITORY:?}"
: "${RUN_ID:?}" "${RUN_EVENT:?}" "${CONCLUSION:?}" "${WORKFLOW_ID:?}" "${GITHUB_OUTPUT:?}"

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
    # A cancelled run is a failure (a timeout, a stalled or lost job) unless a newer run of the
    # same workflow on the same head replaced it: that run routes itself. A newer push is caught
    # below, where the pull request head no longer matches.
    [[ "$WORKFLOW_ID" =~ ^[1-9][0-9]*$ ]] || skip "workflow id is not a number"
    newer=$(gh api "repos/${REPOSITORY}/actions/workflows/${WORKFLOW_ID}/runs?head_sha=${HEAD_SHA}&per_page=100" \
      --jq "[.workflow_runs[] | select(.id > ${RUN_ID})] | length")
    [[ "$newer" == 0 ]] || skip "a newer run on $HEAD_SHA replaced the cancelled run"
    # A person who cancels a run (to free runners, say) is not a failed fix. GitHub marks each job
    # that person cancelled with "The run was canceled by @login."; a timeout or lost runner is not.
    jobs=$(gh api --paginate "repos/${REPOSITORY}/actions/runs/${RUN_ID}/jobs?per_page=100" \
      --jq '.jobs[] | select(.conclusion == "cancelled") | .id')
    for job in $jobs; do
      messages=$(gh api "repos/${REPOSITORY}/check-runs/${job}/annotations" --jq '.[].message')
      [[ "$messages" != *"canceled by @"* ]] || skip "a person cancelled run $RUN_ID"
    done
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
  .state == "OPEN" and all(.labels[]; .name != "needs-owner")
')
[[ "$issue_ok" == true ]] || skip "issue #$issue is closed or already needs an owner"

shas=$(gh api "repos/${REPOSITORY}/pulls/${pr}/commits" --paginate \
  --jq '.[] | select((.parents | length) == 1 and .commit.author.email == "tektum[bot]@users.noreply.github.com" and
    ((.commit.message // "") | split("\n") | any(. == "Agent-Review: true") | not)) | .sha')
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
