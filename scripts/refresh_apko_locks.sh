#!/bin/bash
set -euo pipefail

# Regenerate committed pure APKO locks and propose one image-local branch and pull
# request per changed image. Publication keeps consuming the reviewed committed lock,
# so this script only proposes an update: it never builds, publishes, resolves
# packages for a build, combines images, or writes to the base branch.
#
# An image that cannot be locked gets one "Lock refresh failing: <image>" main-failure
# issue, which starts the maintenance agent; the issue closes when that image next locks.

targets=${1:?usage: refresh_apko_locks.sh TARGETS_JSON}
repository=${REPOSITORY:?REPOSITORY is required}
base_sha=${BASE_SHA:?BASE_SHA is required}
base_branch=${BASE_BRANCH:-main}
architectures=${APKO_ARCHITECTURES:-amd64,arm64}
run_url=${RUN_URL:-}
automerge_workflow=${AUTOMERGE_WORKFLOW:-}
# Only a run that refreshes every lock of every image may close a failure issue, because a
# partial run can lock one flavor of an image whose other flavor still fails.
close_recovered=${CLOSE_RECOVERED_ISSUES:-false}

if [[ ! "$base_sha" =~ ^[0-9a-f]{40}$ ]]; then
  printf '::error title=Lock refresh refused::BASE_SHA "%s" is not a full commit SHA.\n' "$base_sha"
  exit 2
fi

if [[ -z "${GH_TOKEN:-}" ]]; then
  printf '::error title=Lock refresh credential missing::GH_TOKEN must have contents:write and pull-requests:write.\n'
  exit 2
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# apko expands every package it locks into its cache. A refresh of all images
# outgrows the runner disk, so the cache lives in $work and is emptied before an
# image whenever less than this much disk is free.
cache="$work/cache"
cache_min_free_kb=${APKO_CACHE_MIN_FREE_KB:-4194304}

base_tree=$(gh api "repos/${repository}/git/commits/${base_sha}" --jq .tree.sha)
entries="$work/entries.jsonl"
summary="$work/summary.md"
proposals="$work/proposals.md"
: > "$proposals"
failures=0
proposed=0

# True when the automation branch's diff against the base branch is exactly this
# proposal: the same lock paths, the same contents, and nothing else. A branch that
# still carries a stale extra path is not identical, so the caller resets it to a
# fresh commit on the current base instead of leaving that path proposed.
proposal_published() {
  local branch=$1 entries=$2 entry path blob published desired changed
  desired=$(jq -r .path "$entries" | sort)
  if ! changed=$(gh api "repos/${repository}/compare/${base_sha}...${branch}" \
    --jq '.files[].filename' 2>/dev/null); then
    return 1
  fi
  [[ "$(sort <<<"$changed")" == "$desired" ]] || return 1
  while IFS= read -r entry; do
    path=$(jq -r .path <<<"$entry")
    blob=$(jq -r .blob <<<"$entry")
    published=$(gh api "repos/${repository}/contents/${path}?ref=${branch}" --jq .sha 2>/dev/null || true)
    [[ "$published" == "$blob" ]] || return 1
  done < "$entries"
}

open_pull_requests() {
  gh pr list --repo "$repository" --head "$1" --state open --json number --jq length
}

issue_label=main-failure
issues_file="$work/issues.tsv"

# True when Code Quality never started or did not pass on this commit. GitHub can drop those runs
# when many pull requests open at once, they fail when the API rate limit runs out, and they
# cannot be rerun, so the branch ruleset holds the pull request until a new commit starts them.
# A failed lookup is not evidence.
not_scanned() {
  local runs
  runs=$(gh api "repos/${repository}/actions/runs?head_sha=$1&event=dynamic&per_page=100" \
    --jq '[.workflow_runs[] | select((.name | startswith("Code Quality")) and
      (.conclusion | IN(null, "success", "neutral", "skipped")))] | length' 2>/dev/null) &&
    [[ "$runs" == 0 ]]
}

issue_title() {
  printf 'Lock refresh failing: %s' "${1#images/}"
}

# Prints "NUMBER STATE" of every issue with this title, open ones first, newest first.
# Issue tracking never blocks a proposal, and a failing lock already fails the run, so a
# caller turns a failed lookup or write into a warning. Every command here returns on
# failure explicitly because the caller's `||` disables errexit inside the function.
tracked_issue() {
  # The file is the cache, written whole so a failed listing is retried by the next image.
  if [[ ! -f "$issues_file" ]]; then
    gh api --paginate "repos/${repository}/issues?labels=${issue_label}&state=all&per_page=100" \
      --jq '.[] | select(.pull_request | not) | [.number, .state, .title] | @tsv' \
      > "$issues_file.tmp" || return 1
    mv "$issues_file.tmp" "$issues_file" || return 1
  fi
  awk -F'\t' -v title="$1" '$3 == title { print $1, $2 }' "$issues_file" | sort -k2,2r -k1,1nr
}

# An issue written with the workflow token raises no event, so the agent is dispatched.
dispatch_agent() {
  gh workflow run agent.yaml --repo "$repository" --ref "$base_branch" -f "issue=$1" ||
    printf '::warning::could not dispatch the maintenance agent for #%s\n' "$1" >&2
}

report_failure() {
  local context=$1 detail=$2 title found number state duplicate duplicate_state body="$work/issue-body.md" url
  title=$(issue_title "$context")
  found=$(tracked_issue "$title") || return 1
  read -r number state <<<"$(head -n 1 <<<"$found")"
  cat > "$body" <<EOF || return 1
<!-- verity-lock-refresh:${context} -->
The scheduled APKO lock refresh cannot lock \`${context}\`, so its committed lock is stale and
no refresh pull request is proposed.

Latest failure${run_url:+ ($run_url)}:

\`\`\`
${detail}
\`\`\`

Fix the pins in the image recipe on \`main\`; the next refresh writes the lock.
This issue closes automatically after the next successful lock refresh of this image.
EOF
  if [[ -z "$number" ]]; then
    gh label create "$issue_label" --repo "$repository" --force --color B60205 \
      --description "An image keeps failing its trusted main build" || return 1
    url=$(gh issue create --repo "$repository" --label "$issue_label" --title "$title" \
      --body-file "$body") || return 1
    printf 'opened %s\n' "$url"
    dispatch_agent "${url##*/}"
    return 0
  fi
  gh issue edit "$number" --repo "$repository" --body-file "$body" || return 1
  # One issue per image: a later open issue with the same title is a duplicate.
  while read -r duplicate duplicate_state; do
    [[ "$duplicate_state" != open ]] || gh issue close "$duplicate" --repo "$repository" --reason "not planned" \
      --comment "Duplicate of #${number}." || return 1
  done < <(tail -n +2 <<<"$found")
  # A daily update of a still-failing image does not start another run; the bot pull request
  # sweep restarts the agent on an open main-failure issue it has not run on for 24 hours.
  if [[ "$state" != open ]]; then
    gh issue reopen "$number" --repo "$repository" || return 1
    dispatch_agent "$number"
  fi
}

report_recovery() {
  local context=$1 found number state
  [[ "$close_recovered" == true ]] || return 0
  found=$(tracked_issue "$(issue_title "$context")") || return 1
  while read -r number state; do
    [[ "$state" != open ]] || gh issue close "$number" --repo "$repository" --reason completed \
      --comment "Recovered: the lock refresh locked \`${context}\` again${run_url:+ ($run_url)}. Closing." ||
      return 1
  done <<<"$found"
}

queue_automerge() {
  [[ -n "$automerge_workflow" ]] || return 0
  local number
  number=$(gh pr list --repo "$repository" --head "$1" --state open --json number --jq '.[0].number')
  [[ "$number" =~ ^[1-9][0-9]*$ ]]
  gh workflow run "$automerge_workflow" --repo "$repository" --ref "$base_branch" \
    -f "pr-number=$number" -f "head-sha=$2"
}

create_pull_request() {
  local branch=$1 context=$2 summary=$3 message=$4 head=$5 body="$work/body.md"
  {
    printf 'Automated pure APKO lock refresh for "%s".\n\nRefreshed locks:\n\n' "$context"
    cat "$summary"
    printf '\nEach lock was regenerated with the repository-pinned apko against the signed\n'
    printf 'package repositories declared in the image configuration, so publication keeps\n'
    printf 'consuming a reviewed committed lock instead of resolving packages during a build.\n'
    printf '\nReview the package deltas, then merge. Only this image rebuilds.\n'
    if [[ -n "$run_url" ]]; then
      printf '\nProposed by %s\n' "$run_url"
    fi
  } > "$body"
  # GitHub sometimes answers with a server error, with or without opening the pull request. One
  # image must not end the batch: the next refresh recreates a pull request its branch lost.
  local attempt
  for attempt in 1 2 3; do
    if gh pr create --repo "$repository" --base "$base_branch" --head "$branch" \
      --title "$message" --body-file "$body" ||
      [[ "$(open_pull_requests "$branch")" == 1 ]]; then
      queue_automerge "$branch" "$head"
      printf -- '- %s on %s\n' "$context" "$branch" >> "$proposals"
      proposed=$((proposed + 1))
      return
    fi
    [[ "$attempt" -eq 3 ]] || sleep "${PR_CREATE_RETRY_SECONDS:-10}"
  done
  printf '::error title=Lock refresh failed::%s: could not open a pull request for branch "%s".\n' \
    "$context" "$branch"
  failures=1
}

mapfile -t images < <(jq -c '.images[]' "$targets")
for image in "${images[@]}"; do
  context=$(jq -r .context <<<"$image")
  branch=$(jq -r .branch <<<"$image")
  if [[ "$branch" == "$base_branch" || "$branch" != apko-lock/* ]]; then
    printf '::error title=Lock refresh refused::%s resolved to unusable refresh branch "%s".\n' \
      "$context" "$branch"
    exit 2
  fi
  if (( $(df --output=avail -k "$work" | tail -n 1) < cache_min_free_kb )); then
    rm -rf "$cache"
  fi
  message="chore(deps): refresh apko lock for ${context}"
  : > "$entries"
  : > "$summary"
  locked=0
  detail=
  while IFS= read -r lock; do
    flavor=$(jq -r .flavor <<<"$lock")
    config=$(jq -r .config <<<"$lock")
    lockfile=$(jq -r .lockfile <<<"$lock")
    candidate="$work/candidate.json"
    if ! {
      XDG_CACHE_HOME="$cache" apko show-config "$config" >/dev/null &&
        XDG_CACHE_HOME="$cache" apko lock "$config" --arch "$architectures" --output "$candidate"
    } 2> "$work/apko.err"; then
      cat "$work/apko.err" >&2
      detail=$(tail -n 20 "$work/apko.err" | tr -d '`' | cut -c1-500)
      printf '::error title=Lock refresh failed::%s: apko could not lock %s.\n' "$context" "$config"
      locked=1
      break
    fi
    if cmp -s "$candidate" "$lockfile"; then
      continue
    fi
    jq -nc --arg path "$lockfile" --arg blob "$(git hash-object "$candidate")" \
      --rawfile content "$candidate" \
      '{path:$path,mode:"100644",type:"blob",content:$content,blob:$blob}' >> "$entries"
    printf -- '- %s (%s flavor)\n' "$lockfile" "$flavor" >> "$summary"
  done < <(jq -c '.locks[]' <<<"$image")

  if [[ "$locked" -ne 0 ]]; then
    failures=1
    report_failure "$context" "$detail" ||
      printf '::warning title=Lock refresh issue::%s: could not open or update its tracking issue.\n' "$context"
    continue
  fi
  report_recovery "$context" ||
    printf '::warning title=Lock refresh issue::%s: could not close its tracking issue.\n' "$context"
  if [[ ! -s "$entries" ]]; then
    continue
  fi

  if ! head_sha=$(gh api "repos/${repository}/git/ref/heads/${branch}" --jq .object.sha 2>/dev/null); then
    head_sha=
  fi
  open=0
  if [[ -n "$head_sha" ]]; then
    open=$(open_pull_requests "$branch")
    if [[ "$open" -gt 1 ]]; then
      printf '::error title=Lock refresh refused::%s has %s open pull requests for branch "%s".\n' \
        "$context" "$open" "$branch"
      failures=1
      continue
    fi
    if proposal_published "$branch" "$entries"; then
      if [[ "$open" -eq 0 ]]; then
        # The branch already carries this proposal but lost its pull request, so the
        # pull request is recreated without a redundant commit or ref update.
        create_pull_request "$branch" "$context" "$summary" "$message" "$head_sha"
        continue
      fi
      if ! not_scanned "$head_sha"; then
        queue_automerge "$branch" "$head_sha"
        continue
      fi
      printf '%s: Code Quality has no usable run on %s; publishing a new commit.\n' "$context" "$head_sha"
    fi
  fi

  jq -s --arg base "$base_tree" '{base_tree:$base,tree:map({path,mode,type,content})}' \
    "$entries" > "$work/tree.json"
  tree_sha=$(gh api --method POST "repos/${repository}/git/trees" --input "$work/tree.json" --jq .sha)
  commit_sha=$(gh api --method POST "repos/${repository}/git/commits" \
    -f "message=${message}" -f "tree=${tree_sha}" -f "parents[]=${base_sha}" --jq .sha)
  if [[ -n "$head_sha" ]]; then
    gh api --method PATCH "repos/${repository}/git/refs/heads/${branch}" \
      -f "sha=${commit_sha}" -F force=true --silent
  else
    gh api --method POST "repos/${repository}/git/refs" \
      -f "ref=refs/heads/${branch}" -f "sha=${commit_sha}" --silent
  fi

  if [[ "$open" -eq 0 ]]; then
    create_pull_request "$branch" "$context" "$summary" "$message" "$commit_sha"
  else
    queue_automerge "$branch" "$commit_sha"
    printf -- '- %s on %s\n' "$context" "$branch" >> "$proposals"
    proposed=$((proposed + 1))
  fi
done

printf 'proposed %d image lock refresh(es)\n' "$proposed"
if [[ "$proposed" -gt 0 ]]; then
  {
    printf '## APKO lock refresh\n\n'
    cat "$proposals"
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
fi
if [[ "$failures" -ne 0 ]]; then
  exit 1
fi
