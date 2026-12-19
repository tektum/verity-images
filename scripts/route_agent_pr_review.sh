#!/bin/bash
# Usage: REPOSITORY=owner/repo PR_NUMBER=N [REVIEWER=login] [ISSUE=N] GITHUB_OUTPUT=file \
#        scripts/route_agent_pr_review.sh
#
# Decides what a review of an agent pull request means. Read-only: it only calls gh to read.
# The route job runs it on a submitted review (REVIEWER is the review's author); the gate of the
# dispatched run (ISSUE is its issue) runs it again when the run's turn comes, since a run before
# it may have answered the threads. Writes `action` (skip, review or escalate) to GITHUB_OUTPUT.
# review also writes `issue`, `pr`, `pr_branch`, `pr_sha`, `threads` (the unresolved threads a
# trusted account opened) and `reviewers` (the trusted accounts that wrote in them). escalate also
# writes `issue`, `pr`, `second_run_url` and `reason`. Trusted are Shuni, Baz and any person with
# write access. A pull request gets at most three review revisions; then it escalates.
set -euo pipefail

: "${REPOSITORY:?}" "${PR_NUMBER:?}" "${GITHUB_OUTPUT:?}"
max_rounds=3

skip() {
  printf 'action=skip\n' >> "$GITHUB_OUTPUT"
  printf 'skip: %s\n' "$1"
  exit 0
}

[[ "$PR_NUMBER" =~ ^[1-9][0-9]*$ ]] || skip "pull request is not a number"
pr=$PR_NUMBER

# Every gh read lands in a variable first, so a failed read aborts instead of reading as a skip.
pull=$(gh api "repos/${REPOSITORY}/pulls/${pr}" \
  --jq '[.state, .head.ref, .head.sha, .user.login, .head.repo.full_name] | @tsv')
IFS=$'\t' read -r state branch sha author repo <<< "$pull"
[[ "$state" == open ]] || skip "pull request #$pr is $state"
[[ "$author" == "tektum[bot]" ]] || skip "pull request #$pr is not authored by tektum[bot]"
[[ "$repo" == "$REPOSITORY" ]] || skip "pull request #$pr head is not in $REPOSITORY"
[[ "$branch" =~ ^agent/issue-([1-9][0-9]*)-[0-9]+$ ]] || skip "branch $branch is not an agent branch"
issue=${BASH_REMATCH[1]}
[[ -z "${ISSUE:-}" || "$ISSUE" == "$issue" ]] || skip "pull request #$pr is not for issue #$ISSUE"
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || skip "head $sha is not a commit"

issue_ok=$(gh issue view "$issue" --repo "$REPOSITORY" --json state,labels --jq '
  .state == "OPEN" and all(.labels[]; .name != "needs-owner")
')
[[ "$issue_ok" == true ]] || skip "issue #$issue is closed or already needs an owner"

# One line per unresolved thread: its id, then the author of each comment, the opener first.
# GraphQL drops the [bot] suffix of an app's login; it is put back so an app can never pass for
# a person of the same name. A deleted account or any other actor reads as "-".
# shellcheck disable=SC2016 # GraphQL variables, not shell
query='query($owner: String!, $name: String!, $number: Int!, $endCursor: String) {
  repository(owner: $owner, name: $name) { pullRequest(number: $number) {
    reviewThreads(first: 100, after: $endCursor) {
      pageInfo { hasNextPage endCursor }
      nodes { id isResolved comments(first: 100) { nodes { author { __typename login } } } } } } } }'
lines=$(gh api graphql --paginate -f owner="${REPOSITORY%%/*}" -f name="${REPOSITORY#*/}" \
  -F number="$pr" -f query="$query" --jq '
  .data.repository.pullRequest.reviewThreads.nodes[] | select(.isResolved | not) |
  [.id, (.comments.nodes[].author |
    if .__typename == "Bot" then .login + "[bot]" elif .__typename == "User" then .login else "-" end)] |
  join(" ")')

declare -A trust=(["shuni-bot[bot]"]=true ["baz-reviewer[bot]"]=true)
logins=$({ printf '%s\n' "${REVIEWER:-}"; cut -s -d' ' -f2- <<< "$lines" | tr ' ' '\n'; } | sort -u)
while read -r login; do
  [[ -n "$login" && -z "${trust[$login]+set}" ]] || continue
  trust[$login]=false
  # Any other app, or a deleted account, is not trusted.
  [[ "$login" =~ ^[A-Za-z0-9-]+$ ]] || continue
  permission=$(gh api "repos/${REPOSITORY}/collaborators/${login}/permission" --jq .permission)
  case "$permission" in admin | maintain | write) trust[$login]=true ;; esac
done <<< "$logins"
[[ -z "${REVIEWER:-}" || "${trust[$REVIEWER]}" == true ]] || skip "$REVIEWER is not a trusted reviewer"

threads=()
declare -A reviewers=()
while read -ra words; do
  ((${#words[@]})) && [[ "${trust[${words[1]:--}]:-false}" == true ]] || continue
  # The agent had the last word: the thread waits for its opener, not for another round.
  [[ "${words[-1]}" != "tektum[bot]" ]] || continue
  # A thread anyone untrusted wrote in never reaches the model: it waits for a person.
  untrusted=""
  for login in "${words[@]:1}"; do
    [[ "$login" == "tektum[bot]" || "${trust[$login]:-false}" == true ]] || untrusted=$login
  done
  [[ -z "$untrusted" ]] || { printf 'thread %s has a comment by %s, so a person takes it\n' "${words[0]}" "$untrusted"; continue; }
  [[ "${words[0]}" =~ ^PRRT_[A-Za-z0-9_-]+$ ]] || skip "thread id ${words[0]} is not a review thread"
  threads+=("${words[0]}")
  for login in "${words[@]:1}"; do
    [[ "${trust[$login]}" != true ]] || reviewers[$login]=1
  done
done <<< "$lines"
((${#threads[@]})) || skip "pull request #$pr has no unresolved thread a trusted reviewer opened"

# The publish step marks each revision with a comment of its own on the pull request.
counts=$(gh api --paginate "repos/${REPOSITORY}/issues/${pr}/comments?per_page=100" --jq '
  [.[] | select(.user.login == "tektum[bot]" and (.body | contains("<!-- agent-review -->")))] | length')
rounds=$(jq -s add <<< "$counts")

{
  printf 'issue=%s\n' "$issue"
  printf 'pr=%s\n' "$pr"
  if ((rounds >= max_rounds)); then
    printf 'action=escalate\n'
    printf 'second_run_url=https://github.com/%s/actions/runs/%s\n' "$REPOSITORY" "${GITHUB_RUN_ID:?}"
    printf 'reason=Reviewers still have unresolved threads after %s agent revisions\n' "$rounds"
  else
    printf 'action=review\n'
    printf 'pr_branch=%s\n' "$branch"
    printf 'pr_sha=%s\n' "$sha"
    printf 'threads=%s\n' "${threads[*]}"
    printf 'reviewers=%s\n' "${!reviewers[*]}"
  fi
} >> "$GITHUB_OUTPUT"
printf 'pull request #%s for issue #%s: %s open thread(s), %s revision(s) so far\n' \
  "$pr" "$issue" "${#threads[@]}" "$rounds"
