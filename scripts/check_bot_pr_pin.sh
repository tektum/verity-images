#!/bin/bash
# Pin a bot-pr-failure issue to the bot pull request head the sweep validated.
#
# The sweep (bot_pr_failure_alerts.sh) writes that head into the issue as `- Head: <sha>`, after
# checking that only GitHub-signed bot commits lead to it. The agent may build on that bot pull
# request only while it is still open, still at that head, and still one that policy lets merge
# without a person: a bot enabled auto-merge on it. Renovate enables auto-merge only for a minor or
# patch source update (renovate.json packageRules, docs/POLICY.md#update-cadence) and tektum[bot]
# only for its validated classes, so a major, literal-stream or disabled-image bump waits for a
# person. Anything else fails closed.
#
# Prints the pinned head for a bot-pr-failure issue, nothing for any other issue.
#
# usage: REPOSITORY=owner/repo ISSUE=N check_bot_pr_pin.sh
set -euo pipefail

repository=${REPOSITORY:?REPOSITORY is required}
issue=${ISSUE:?ISSUE is required}
fail() {
  printf 'bot pull request of #%s: %s\n' "$issue" "$1" >&2
  exit 1
}
[[ "$issue" =~ ^[1-9][0-9]*$ ]] || fail "the issue is not a number"

info=$(gh api "repos/${repository}/issues/${issue}" --jq '
  if any(.labels[]; .name == "bot-pr-failure") then
    [.user.login,
      ((.title | capture("^Bot pull request failing: #(?<n>[1-9][0-9]*)$").n) // "-"),
      (((.body // "") | capture("(?m)^- Head: (?<s>[0-9a-f]{40})$").s) // "-")] | @tsv
  else "" end')
[[ -n "$info" ]] || exit 0
IFS=$'\t' read -r author pr head <<< "$info"
[[ "$author" == "github-actions[bot]" ]] || fail "the issue was not opened by the sweep"
[[ "$pr" != - && "$head" != - ]] || fail "the issue pins no pull request head"

pull=$(gh api "repos/${repository}/pulls/${pr}" --jq '[.state, .head.sha, (.auto_merge.enabled_by.login // "-")] | @tsv')
IFS=$'\t' read -r state sha enabler <<< "$pull"
[[ "$state" == open ]] || fail "#${pr} is ${state}"
[[ "$sha" == "$head" ]] || fail "#${pr} moved from the pinned head ${head} to ${sha}"
[[ "$enabler" == "renovate[bot]" || "$enabler" == "tektum[bot]" ]] ||
  fail "no bot enabled auto-merge on #${pr}, so a person reviews it"
printf '%s\n' "$head"
