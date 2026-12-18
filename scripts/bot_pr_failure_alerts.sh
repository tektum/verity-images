#!/bin/bash
# Hand failing bot pull requests and stale maintenance issues to the maintenance agent.
#
# 1. Each open `bot-pr-failure` issue closes once its bot pull request is closed, merged or
#    green. When the agent's replacement pull request (`agent/issue-<issue>-*`) merged, the
#    leftover bot pull request is closed as superseded first.
# 2. An open bot pull request (renovate, renovate-apk, apko-lock, local-package-revision) whose
#    commits are all by bots, with lint, build-gate or apk-gate failed on its head for at least
#    six hours and no check pending, gets one `bot-pr-failure` issue and one agent run. The issue
#    holds only numbers, the branch and run links: never the pull request body.
# 3. An open main-failure issue, or a blocked-upstream issue due for a recheck, with no agent run
#    in 24 hours is dispatched again. Neither waits for an owner.
# At most MAX_DISPATCH agent runs start per sweep; a bot pull request beyond the budget gets its
# issue on a later sweep, so an issue never exists without its run.
#
# usage: REPOSITORY=owner/repo [MAX_DISPATCH=5] [NOW=epoch] bot_pr_failure_alerts.sh
set -euo pipefail

repository=${REPOSITORY:?REPOSITORY is required}
max_dispatch=${MAX_DISPATCH:-5}
now=${NOW:-$(date -u +%s)}
[[ "$repository" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || { printf 'REPOSITORY is not owner/repo\n' >&2; exit 1; }
[[ "$max_dispatch" =~ ^[0-9]+$ && "$now" =~ ^[0-9]+$ ]] || { printf 'MAX_DISPATCH and NOW must be numbers\n' >&2; exit 1; }

label=bot-pr-failure
title_prefix='Bot pull request failing: #'
failure_age=$((6 * 3600))
dispatched=0

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# dispatch ISSUE: start one agent run while the budget lasts; a failed start is a warning.
dispatch() {
  ((dispatched < max_dispatch)) || return 1
  dispatched=$((dispatched + 1))
  if gh workflow run agent.yaml --repo "$repository" --ref main -f "issue=$1"; then
    printf 'dispatched the maintenance agent for #%s\n' "$1"
  else
    printf '::warning::could not dispatch the maintenance agent for #%s\n' "$1" >&2
  fi
}

# checks SHA: prints `pending`, `green`, `failing <completed epoch> <run url>...` or `other`
# from the newest check run of each name on that commit.
checks() {
  gh api --paginate "repos/${repository}/commits/$1/check-runs?per_page=100" \
    --jq '.check_runs[] | {id, name, status, conclusion, completed_at, html_url}' |
    jq -rs '
      (group_by(.name) | map(max_by(.id))) as $latest |
      ($latest | map(select(.name | IN("lint", "build-gate", "apk-gate")))) as $gates |
      ($gates | map(select(.conclusion == "failure"))) as $failed |
      if any($latest[]; .status != "completed") then "pending"
      elif ($failed | length) > 0 then
        "failing \($failed | map(.completed_at | fromdateiso8601) | max) " +
        ($failed | map(.html_url | sub("/job/.*$"; "")) | unique | join(" "))
      elif ($gates | length) == 3 and all($gates[]; .conclusion == "success") then "green"
      else "other" end'
}

# 1. Close the issues whose bot pull request no longer needs the agent.
gh label create "$label" --repo "$repository" --force --color D93F0B \
  --description "A bot pull request keeps failing its required checks"
issues=$(gh api --paginate "repos/${repository}/issues?state=open&labels=${label}&per_page=100" \
  --jq '.[] | select(.pull_request | not) | [.number, .title] | @tsv')
tracked=" "
while IFS=$'\t' read -r issue title; do
  [[ -n "$issue" ]] || continue
  pr=${title#"$title_prefix"}
  [[ "$pr" =~ ^[1-9][0-9]*$ ]] || continue
  tracked+="${pr} "
  # Every gh read lands in a variable first, so a failed read aborts the sweep (set -e)
  # instead of reading as "nothing to do".
  pull=$(gh api "repos/${repository}/pulls/${pr}" --jq '[.state, (.merged_at != null), .head.sha] | @tsv')
  IFS=$'\t' read -r state merged sha <<< "$pull"
  # The agent's publish job names its pull request on the issue.
  replacements=$(gh api --paginate "repos/${repository}/issues/${issue}/comments?per_page=100" \
    --jq '.[] | select(.user.login == "tektum[bot]") | .body |
      scan("Pull request: https://github.com/'"$repository"'/pull/([0-9]+)")[0]')
  superseded=""
  for replacement in $replacements; do
    superseded=$(gh api "repos/${repository}/pulls/${replacement}" --jq \
      'select(.merged_at != null and (.head.ref | startswith("agent/issue-'"$issue"'-"))) | .number')
    [[ -z "$superseded" ]] || break
  done
  if [[ -n "$superseded" ]]; then
    [[ "$state" != open ]] || gh pr close "$pr" --repo "$repository" \
      --comment "Superseded by #${superseded}, which fixed the failure tracked in #${issue}."
    reason="replacement pull request #${superseded} merged"
  elif [[ "$merged" == true ]]; then
    reason="pull request #${pr} merged"
  elif [[ "$state" != open ]]; then
    reason="pull request #${pr} was closed"
  else
    result=$(checks "$sha")
    [[ "$result" == green ]] || continue
    reason="pull request #${pr} passes its required checks"
  fi
  gh issue close "$issue" --repo "$repository" --reason completed --comment "Closing: ${reason}."
  printf 'closed #%s: %s\n' "$issue" "$reason"
done <<< "$issues"

# 2. Open one issue and start one agent run per failing bot pull request.
open_pulls=$(gh api --paginate "repos/${repository}/pulls?state=open&per_page=100" --jq '.[] |
  select(.head.repo.full_name == "'"$repository"'") |
  {number, ref: .head.ref, sha: .head.sha, draft, user: .user.login}')
pulls=$(jq -r 'select((.draft | not) and .user != "dependabot[bot]" and
  (.ref | test("^(renovate|renovate-apk|apko-lock|local-package-revision)/"))) | [.number, .ref, .sha] | @tsv' <<< "$open_pulls")
while IFS=$'\t' read -r pr branch sha; do
  [[ -n "$pr" && "$tracked" != *" ${pr} "* ]] || continue
  ((dispatched < max_dispatch)) || break
  # Any commit not made by a bot means a person is on it.
  human=$(gh api --paginate "repos/${repository}/pulls/${pr}/commits?per_page=100" --jq '.[] |
    select(((.author.type // "") == "Bot" or (.commit.author.email | test("\\[bot\\]@users\\.noreply\\.github\\.com$"))) |
      not) | .sha')
  [[ -z "$human" ]] || { printf 'skip #%s: a person committed to it\n' "$pr"; continue; }
  result=$(checks "$sha")
  read -r -a fields <<< "$result"
  [[ "${fields[0]}" == failing ]] || continue
  ((now - fields[1] >= failure_age)) || { printf 'skip #%s: failing for under 6 hours\n' "$pr"; continue; }
  {
    printf -- '- Pull request: #%s\n- Branch: %s\n- Head: %s\n- Failing runs:\n' "$pr" "$branch" "$sha"
    printf '  - %s\n' "${fields[@]:2}"
  } > "$work/body.md"
  url=$(gh issue create --repo "$repository" --label "$label" --title "${title_prefix}${pr}" --body-file "$work/body.md")
  printf 'opened %s for #%s\n' "$url" "$pr"
  dispatch "${url##*/}"
done <<< "$pulls"

# 3. Dispatch maintenance issues the agent has not run on in 24 hours, oldest first. An issue
#    with an open agent pull request is left to that pull request's retry and escalation.
with_pull=" $(jq -r '.ref | capture("^agent/issue-(?<n>[0-9]+)-").n' <<< "$open_pulls" | tr '\n' ' ') "
since=$(date -u -d "@$((now - 24 * 3600))" +%Y-%m-%dT%H:%M:%SZ)
recent=" $(gh api --paginate "repos/${repository}/actions/workflows/agent.yaml/runs?created=%3E%3D${since}&per_page=100" \
  --jq '.workflow_runs[] | select(.conclusion != "skipped") |
    .display_title | capture("^Maintenance agent: #(?<n>[0-9]+)$").n' | tr '\n' ' ') "
open_issues() {
  gh api --paginate "repos/${repository}/issues?state=open&labels=$1&per_page=100" \
    --jq '.[] | select((.pull_request | not) and all(.labels[]; .name != "needs-owner")) | .number'
}
failing=$(open_issues main-failure)
due=$(open_issues blocked-upstream,recheck-due)
stale=$(printf '%s\n%s\n' "$failing" "$due" | sort -nu)
for issue in $stale; do
  [[ "$recent" != *" ${issue} "* && "$with_pull" != *" ${issue} "* ]] || continue
  dispatch "$issue" || break
done
printf '%s of %s agent runs started\n' "$dispatched" "$max_dispatch"
