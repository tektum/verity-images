#!/bin/bash
# Hand failing bot pull requests and stale maintenance issues to the maintenance agent.
#
# 1. Each open `bot-pr-failure` issue the sweep opened closes once its bot pull request is
#    closed, merged, green, or moved past the head the issue pins. A merged agent pull request
#    (`agent/issue-<issue>-*`) whose body says `Supersedes #<pr>` replaced the bot change, so the
#    leftover bot pull request is closed as superseded. Any other merged agent pull request fixed
#    main: the bot pull request stays open, and a Renovate one is labelled `rebase`, because
#    Renovate rebases only a conflicted branch on its own (rebaseWhen=conflicted).
# 2. An open bot pull request (renovate, renovate-apk, apko-lock, local-package-revision) that a
#    known bot opened, on which a bot enabled auto-merge, whose commits are all GitHub-signed
#    commits of known bots, that is at least six hours old and whose head fails lint, build-gate or
#    apk-gate (or never got one of them) with no check pending, gets one `bot-pr-failure` issue and
#    one agent run. Auto-merge is the policy line: Renovate enables it for a minor or patch source
#    update and never for a major, literal-stream or disabled-image bump (renovate.json,
#    docs/POLICY.md#update-cadence), which stays red for a person. The issue holds only numbers,
#    the branch, the head it pins and run links: never the pull request body.
# 3. An open main-failure or due blocked-upstream issue that a bot opened, or a bot-pr-failure
#    issue the agent never answered, with no agent run in 24 hours, is dispatched again, unless
#    its latest answer points to a blocked-upstream issue that is open and not due. An issue goes
#    to an owner (needs-owner) instead when its agent pull request has been open for 24 hours, or
#    when three agent answers brought no merged fix.
# At most MAX_DISPATCH agent runs start per sweep; a bot pull request beyond the budget gets its
# issue on a later sweep.
#
# usage: REPOSITORY=owner/repo [MAX_DISPATCH=5] [NOW=epoch] [OWNER=login] bot_pr_failure_alerts.sh
set -euo pipefail

repository=${REPOSITORY:?REPOSITORY is required}
max_dispatch=${MAX_DISPATCH:-5}
now=${NOW:-$(date -u +%s)}
[[ "$repository" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || { printf 'REPOSITORY is not owner/repo\n' >&2; exit 1; }
[[ "$max_dispatch" =~ ^[0-9]+$ && "$now" =~ ^[0-9]+$ ]] || { printf 'MAX_DISPATCH and NOW must be numbers\n' >&2; exit 1; }

label=bot-pr-failure
title_prefix='Bot pull request failing: #'
day=$((24 * 3600))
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

# to_owner ISSUE REASON: stop dispatching the issue and hand it to an owner.
to_owner() {
  gh issue edit "$1" --repo "$repository" --add-label needs-owner ${OWNER:+--add-assignee "$OWNER"}
  gh issue comment "$1" --repo "$repository" --body "The maintenance agent stops here: $2. An owner takes it from here."
  printf 'needs-owner #%s: %s\n' "$1" "$2"
}

# checks SHA: prints `pending`, `green`, `other`, or `failing` followed by one line per failed run
# or missing gate, from the newest check run of each name on that commit. A gate that never
# reported counts as failing once every other check finished over an hour ago.
checks() {
  gh api --paginate "repos/${repository}/commits/$1/check-runs?per_page=100" \
    --jq '.check_runs[] | {id, name, status, conclusion, completed_at, html_url}' |
    jq -rs --argjson now "$now" '
      (group_by(.name) | map(max_by(.id))) as $latest |
      ($latest | map(select(.name | IN("lint", "build-gate", "apk-gate")))) as $gates |
      ($gates | map(select(.conclusion | IN("failure", "cancelled", "timed_out")))) as $failed |
      (["lint", "build-gate", "apk-gate"] - [$gates[].name]) as $missing |
      if any($latest[]; .status != "completed") then "pending"
      elif ($failed | length) > 0 or (($missing | length) > 0 and ($latest | length) > 0 and
          $now - ([$latest[].completed_at | fromdateiso8601] | max) >= 3600) then
        "failing", ($failed | map(.html_url | sub("/job/.*$"; "")) | unique[]),
        ($missing[] | "\(.) never reported on this head")
      elif ($missing | length) == 0 and all($gates[]; .conclusion == "success") then "green"
      else "other" end'
}

# 1. Close the issues whose bot pull request no longer needs the agent.
gh label create "$label" --repo "$repository" --force --color D93F0B \
  --description "A bot pull request keeps failing its required checks"
issues=$(gh api --paginate "repos/${repository}/issues?state=open&labels=${label}&per_page=100" \
  --jq '.[] | select((.pull_request | not) and .user.login == "github-actions[bot]") |
    [.number, .title, any(.labels[]; .name == "needs-owner"),
      (((.body // "") | capture("(?m)^- Head: (?<s>\\S+)$").s) // "-")] | @tsv')
tracked=" "
unanswered=""
while IFS=$'\t' read -r issue title needs_owner pinned; do
  [[ -n "$issue" ]] || continue
  pr=${title#"$title_prefix"}
  [[ "$pr" =~ ^[1-9][0-9]*$ ]] || continue
  tracked+="${pr} "
  # Every gh read lands in a variable first, so a failed read aborts the sweep (set -e)
  # instead of reading as "nothing to do".
  pull=$(gh api "repos/${repository}/pulls/${pr}" --jq '[.state, (.merged_at != null), .head.sha, .head.ref,
    ((.auto_merge.enabled_by.login // "") | IN("renovate[bot]", "tektum[bot]"))] | @tsv')
  IFS=$'\t' read -r state merged sha branch eligible <<< "$pull"
  # The agent's publish job comments its outcome on the issue, naming its pull request.
  answers=$(gh api --paginate "repos/${repository}/issues/${issue}/comments?per_page=100" \
    --jq '.[] | select(.user.login == "tektum[bot]") | .body')
  replacements=$(jq -Rr 'scan("Pull request: https://github.com/'"$repository"'/pull/([0-9]+)")[0]' <<< "$answers")
  superseded=""
  fixed=""
  for replacement in $replacements; do
    found=$(gh api "repos/${repository}/pulls/${replacement}" --jq \
      'select(.merged_at != null and (.head.ref | startswith("agent/issue-'"$issue"'-"))) |
        [.number, ((.body // "") | test("(^|\\s)Supersedes #'"$pr"'($|[^0-9])"))] | @tsv')
    [[ -n "$found" ]] || continue
    if [[ "${found#*$'\t'}" == true ]]; then
      superseded=${found%%$'\t'*}
      break
    fi
    fixed=${found%%$'\t'*}
  done
  if [[ -n "$superseded" ]]; then
    [[ "$state" != open ]] || gh pr close "$pr" --repo "$repository" \
      --comment "Superseded by #${superseded}, which fixed the failure tracked in #${issue}."
    reason="replacement pull request #${superseded} merged"
  elif [[ "$merged" == true ]]; then
    reason="pull request #${pr} merged"
  elif [[ "$state" != open ]]; then
    reason="pull request #${pr} was closed"
  elif [[ -n "$fixed" ]]; then
    # The fix is on main and the bot change still has to land: rebase it rather than drop it.
    if [[ "$branch" == renovate* ]]; then
      gh api --method POST "repos/${repository}/issues/${pr}/labels" -f 'labels[]=rebase' > /dev/null
    fi
    reason="fix #${fixed} merged on main; pull request #${pr} stays open to be rebased onto it"
  elif [[ "$sha" != "$pinned" ]]; then
    reason="pull request #${pr} moved past the pinned head; a new issue follows if it stays red"
  else
    result=$(checks "$sha")
    if [[ "$result" != green ]]; then
      # A failed dispatch or a run that died before an outcome leaves no answer: try again in step 3.
      if [[ "$needs_owner" != true && "$eligible" != true ]]; then
        to_owner "$issue" "no bot enables auto-merge on pull request #${pr} any more, so a person reviews it"
      elif [[ -z "$answers" && "$needs_owner" != true ]]; then
        unanswered+="${issue}"$'\n'
      fi
      continue
    fi
    reason="pull request #${pr} passes its required checks"
  fi
  gh issue close "$issue" --repo "$repository" --reason completed --comment "Closing: ${reason}."
  printf 'closed #%s: %s\n' "$issue" "$reason"
done <<< "$issues"

# 2. Open one issue and start one agent run per failing bot pull request.
open_pulls=$(gh api --paginate "repos/${repository}/pulls?state=open&per_page=100" --jq '.[] |
  select(.head.repo.full_name == "'"$repository"'") |
  {number, ref: .head.ref, sha: .head.sha, draft, user: .user.login, created: .created_at,
    auto: (.auto_merge.enabled_by.login // "-")}')
bots='["renovate[bot]", "github-actions[bot]", "tektum[bot]"]'
pulls=$(jq -r --argjson bots "$bots" 'select((.draft | not) and (.user | IN($bots[])) and
  (.ref | test("^(renovate|renovate-apk|apko-lock|local-package-revision)/"))) |
  [.number, .ref, .sha, (.created | fromdateiso8601), .auto] | @tsv' <<< "$open_pulls")
while IFS=$'\t' read -r pr branch sha created auto; do
  [[ -n "$pr" && "$tracked" != *" ${pr} "* ]] || continue
  ((dispatched < max_dispatch)) || break
  if [[ "$auto" != "renovate[bot]" && "$auto" != "tektum[bot]" ]]; then
    printf 'skip #%s: no bot enabled auto-merge, so a person reviews it\n' "$pr"
    continue
  fi
  # A bot re-pushes a red branch (the lock refresh daily), so the age is the pull request's.
  ((now - created >= 6 * 3600)) || { printf 'skip #%s: opened under 6 hours ago\n' "$pr"; continue; }
  # A git author email can be set by anyone, so a bot commit must also be signed by GitHub
  # (committer web-flow, verified). Any other commit means a person is on it.
  commits=$(gh api --paginate "repos/${repository}/pulls/${pr}/commits?per_page=100" \
    --jq '.[] | {sha, author: .author.login, committer: .committer.login, verified: .commit.verification.verified}')
  human=$(jq -r --argjson bots "$bots" \
    'select((.author | IN($bots[])) and .committer == "web-flow" and .verified == true | not) | .sha' <<< "$commits")
  [[ -z "$human" ]] || { printf 'skip #%s: a person committed to it\n' "$pr"; continue; }
  result=$(checks "$sha")
  [[ "${result%%$'\n'*}" == failing ]] || continue
  {
    printf -- '- Pull request: #%s\n- Branch: %s\n- Head: %s\n- Failing runs:\n' "$pr" "$branch" "$sha"
    sed -n '2,$s/^/  - /p' <<< "$result"
  } > "$work/body.md"
  url=$(gh issue create --repo "$repository" --label "$label" --title "${title_prefix}${pr}" --body-file "$work/body.md")
  printf 'opened %s for #%s\n' "$url" "$pr"
  dispatch "${url##*/}"
done <<< "$pulls"

# 3. Dispatch maintenance issues the agent has not run on in 24 hours, oldest first.
declare -A agent_pull
while read -r issue number created; do
  [[ -z "$issue" ]] || agent_pull[$issue]="$number $created"
done < <(jq -r 'select(.ref | test("^agent/issue-[0-9]+-")) |
  "\(.ref | capture("^agent/issue-(?<n>[0-9]+)-").n) \(.number) \(.created | fromdateiso8601)"' <<< "$open_pulls")
since=$(date -u -d "@$((now - day))" +%Y-%m-%dT%H:%M:%SZ)
recent=" $(gh api --paginate "repos/${repository}/actions/workflows/agent.yaml/runs?created=%3E%3D${since}&per_page=100" \
  --jq '.workflow_runs[] | select(.conclusion != "skipped") |
    .display_title | capture("^Maintenance agent: #(?<n>[0-9]+)$").n' | tr '\n' ' ') "
# Only issues a bot opened: the agent reads the body, and the agent gate refuses the rest anyway.
open_issues() {
  gh api --paginate "repos/${repository}/issues?state=open&labels=$1&per_page=100" \
    --jq '.[] | select((.pull_request | not) and all(.labels[]; .name != "needs-owner") and
      (.user.login | IN("github-actions[bot]", "tektum[bot]"))) | .number'
}
failing=$(open_issues main-failure)
due=$(open_issues blocked-upstream,recheck-due)
rechecks=" ${due//$'\n'/ } "
stale=$(printf '%s\n%s\n%s' "$failing" "$due" "$unanswered" | sort -nu)
for issue in $stale; do
  ((dispatched < max_dispatch)) || break
  [[ "$recent" != *" ${issue} "* ]] || continue
  # An open agent pull request is left to its retry and escalation, for a day.
  if [[ -n "${agent_pull[$issue]:-}" ]]; then
    read -r number created <<< "${agent_pull[$issue]}"
    if ((now - created >= day)); then
      to_owner "$issue" "agent pull request #${number} has been open for over 24 hours"
    fi
    continue
  fi
  answers=$(gh api --paginate "repos/${repository}/issues/${issue}/comments?per_page=100" \
    --jq '[.[] | select(.user.login == "tektum[bot]") | .body]' | jq -s 'add // []')
  # The latest answer named a blocked-upstream issue: wait until that issue is due again.
  blocker=$(jq -r '(last // "") | [scan("Blocked upstream: (?:\\S*/issues/|#)([0-9]+)")[0]] | last // empty' <<< "$answers")
  if [[ -n "$blocker" ]]; then
    waiting=$(gh api "repos/${repository}/issues/${blocker}" --jq '.state == "open" and all(.labels[]; .name != "recheck-due")')
    if [[ "$waiting" == true ]]; then
      printf 'skip #%s: blocked upstream by #%s until it is due\n' "$issue" "$blocker"
      continue
    fi
  fi
  # A recheck is paced by its recheck date; any other issue gets three answered runs.
  if [[ "$rechecks" != *" ${issue} "* ]] && (($(jq length <<< "$answers") >= 3)); then
    merged=""
    for fix in $(jq -r '.[] | scan("Pull request: https://github.com/'"$repository"'/pull/([0-9]+)")[0]' <<< "$answers"); do
      merged=$(gh api "repos/${repository}/pulls/${fix}" --jq \
        'select(.merged_at != null and (.head.ref | startswith("agent/issue-'"$issue"'-"))) | .number')
      [[ -z "$merged" ]] || break
    done
    if [[ -z "$merged" ]]; then
      to_owner "$issue" "three agent runs answered without a merged fix"
      continue
    fi
  fi
  dispatch "$issue" || break
done
printf '%s of %s agent runs started\n' "$dispatched" "$max_dispatch"
