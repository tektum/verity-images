#!/bin/bash
# Pin a bot-pr-failure or pr-failure issue to the pull request head the sweep validated.
#
# The sweep (bot_pr_failure_alerts.sh) writes that head into the issue as `- Head: <sha>`, after
# checking that only GitHub-signed bot commits lead to it (a bot pull request) or that a person with
# write access opened it (a pr-failure issue). The agent may build on that pull request only while
# it is still open and still at that head. A bot one must also still be one that policy lets merge
# without a person: a bot enabled auto-merge on it. Renovate enables auto-merge only for a minor or
# patch source update (renovate.json packageRules, docs/POLICY.md#update-cadence) and tektum[bot]
# only for its validated classes, so a major, literal-stream or disabled-image bump waits for a
# person. Anything else fails closed.
#
# Prints `head=<sha>` for a bot-pr-failure issue. For a pr-failure issue it also prints `pr=<n>` and
# `base=<branch>`: the agent works on that head and its fix is proposed into that branch. Nothing for
# any other issue. The lines suit $GITHUB_OUTPUT.
#
# usage: REPOSITORY=owner/repo ISSUE=N check_bot_pr_pin.sh
set -euo pipefail

repository=${REPOSITORY:?REPOSITORY is required}
issue=${ISSUE:?ISSUE is required}
fail() {
  printf 'pull request of #%s: %s\n' "$issue" "$1" >&2
  exit 1
}
[[ "$issue" =~ ^[1-9][0-9]*$ ]] || fail "the issue is not a number"

# shellcheck disable=SC2016 # jq program, expanded by jq
info=$(gh api "repos/${repository}/issues/${issue}" --jq '
  (if any(.labels[]; .name == "bot-pr-failure") then "Bot pull request failing"
    elif any(.labels[]; .name == "pr-failure") then "Pull request failing" else "" end) as $prefix |
  if $prefix == "" then "" else
    [.user.login, ($prefix | startswith("Bot")),
      ((.title | capture("^" + $prefix + ": #(?<n>[1-9][0-9]*)$").n) // "-"),
      (((.body // "") | capture("(?m)^- Head: (?<s>[0-9a-f]{40})$").s) // "-")] | @tsv end')
[[ -n "$info" ]] || exit 0
IFS=$'\t' read -r author bot pr head <<< "$info"
[[ "$author" == "github-actions[bot]" ]] || fail "the issue was not opened by the sweep"
[[ "$pr" != - && "$head" != - ]] || fail "the issue pins no pull request head"

pull=$(gh api "repos/${repository}/pulls/${pr}" --jq '[.state, .head.sha, (.auto_merge.enabled_by.login // "-"),
  .head.ref, .head.repo.full_name, .user.login] | @tsv')
IFS=$'\t' read -r state sha enabler ref repo opener <<< "$pull"
[[ "$state" == open ]] || fail "#${pr} is ${state}"
[[ "$sha" == "$head" ]] || fail "#${pr} moved from the pinned head ${head} to ${sha}"
if [[ "$bot" == true ]]; then
  [[ "$enabler" == "renovate[bot]" || "$enabler" == "tektum[bot]" ]] ||
    fail "no bot enabled auto-merge on #${pr}, so a person reviews it"
  printf 'head=%s\n' "$head"
else
  [[ "$repo" == "$repository" ]] || fail "#${pr} is not a branch of ${repository}"
  # Asked at the gate and again right before the push: access may have been removed in between.
  permission=$(gh api "repos/${repository}/collaborators/${opener}/permission" --jq .permission)
  [[ "$permission" == admin || "$permission" == maintain || "$permission" == write ]] ||
    fail "${opener}, who opened #${pr}, has no write access"
  printf 'head=%s\npr=%s\nbase=%s\n' "$head" "$pr" "$ref"
fi
