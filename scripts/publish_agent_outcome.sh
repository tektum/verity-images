#!/bin/bash
# Publish what the maintenance agent proposed. The agent has no write access: it
# leaves an outcome.json and, for a fix, a changes.patch. This script, which runs
# without any model in the loop, checks them and performs the one allowed action.
#
# A retry revises a pull request the agent already opened. It is on when PR_NUMBER
# is set, and PR_BRANCH must then be that pull request's agent branch. A fix goes
# onto that branch as a new commit (never a force-push); blocked and owner close
# the pull request first; pending and rebuild are refused. A pull request closed while
# the retry ran is left alone and nothing is published.
#
# A review revision is a retry that answers review threads. REVIEW_THREADS lists the
# unresolved threads of trusted reviewers that the gate checked; the outcome's `replies`
# may answer only those, each once. A fix or pending (no change) posts the comment on the
# pull request with a marker that counts the revisions, pushes the commit of a fix, then
# replies to each thread and resolves it.
#
# A fix for a pr-failure issue starts a new agent branch from the head of the person's pull request
# that the issue pins, and is proposed into their branch with a link on their pull request. It is
# never pushed to their branch and never set to auto-merge.
#
# usage: REPOSITORY=owner/repo ISSUE=N RUN_ID=N [PR_NUMBER=N PR_BRANCH=agent/issue-N-M [PR_SHA=sha]
#   [REVIEW_THREADS="PRRT_... ..."]] publish_agent_outcome.sh OUTPUT_DIR
set -euo pipefail

repository=${REPOSITORY:?REPOSITORY is required}
issue=${ISSUE:?ISSUE is required}
run_id=${RUN_ID:?RUN_ID is required}
out=${1:?usage: publish_agent_outcome.sh OUTPUT_DIR}
retry=${PR_NUMBER:-}
review=${REVIEW_THREADS:-}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() {
  printf '%s\n' "$1" >&2
  exit 1
}

field() {
  jq -r --arg key "$1" '.[$key] // "" | tostring' "$out/outcome.json"
}

jq -e '
  (.outcome | IN("fix", "blocked", "owner", "pending", "rebuild")) and
  (.comment | type == "string" and length > 0 and length < 60000)
' "$out/outcome.json" >/dev/null || fail "outcome.json needs outcome fix, blocked, owner, pending or rebuild and a comment"

outcome=$(field outcome)
field comment > "$work/comment.md"
# factory_metrics.py counts outcomes from this marker. It follows the model's
# text, so the last marker in a comment is always this one.
printf '\n<!-- agent-outcome: %s -->\n' "$outcome" >> "$work/comment.md"

if [[ -n "$review" ]]; then
  [[ -n "$retry" ]] || fail "REVIEW_THREADS needs PR_NUMBER"
  # Only the threads the gate checked, each once. Every other thread is refused.
  jq -e --arg threads "$review" '($threads | split(" ")) as $ok | .replies // [] |
    type == "array" and (map(.thread) | length == (unique | length)) and all(.[];
      type == "object" and (.thread | IN($ok[])) and (.body | type == "string" and length > 0 and length < 60000))
  ' "$out/outcome.json" >/dev/null || fail "replies may answer only the review threads the gate checked, each once"
  # A thread left without an answer would hold the merge with no round left to answer it.
  [[ "$outcome" != fix && "$outcome" != pending ]] ||
    jq -e --arg threads "$review" '(.replies // [] | map(.thread) | sort) == ($threads | split(" ") | sort)' \
      "$out/outcome.json" >/dev/null || fail "a review revision needs one reply per review thread the gate checked"
  printf '<!-- agent-review -->\n' >> "$work/comment.md"
elif jq -e 'has("replies")' "$out/outcome.json" >/dev/null; then
  fail "replies are only allowed on a review revision"
fi

if [[ -n "$retry" ]]; then
  [[ "$retry" =~ ^[1-9][0-9]*$ ]] || fail "PR_NUMBER is not a pull request number"
  [[ "${PR_BRANCH:-}" =~ ^agent/issue-"${issue}"-[0-9]+$ ]] || fail "PR_BRANCH is not an agent branch of issue ${issue}"
  [[ "$outcome" != rebuild && ("$outcome" != pending || -n "$review") ]] || fail "$outcome is not allowed on a retry"
  pr_state=$(gh api "repos/${repository}/pulls/${retry}" --jq .state)
  if [[ "$pr_state" != open ]]; then
    printf 'pull request #%s is %s, so the retry publishes nothing\n' "$retry" "$pr_state"
    exit 0
  fi
fi

# Close the pull request a retry gave up on. Called only after every check passed.
close_pr() {
  [[ -z "$retry" ]] ||
    gh pr close "$retry" --repo "$repository" --comment "The agent revised this fix for #${issue} and chose ${outcome} instead. See the issue."
}

case "$outcome" in
  fix)
    title=$(field pr_title)
    [[ "$title" != *$'\n'* && "$title" =~ ^(fix|feat|chore|test)\([a-z0-9./_-]+\):\ .{1,120}$ ]] ||
      fail "pr_title is not a one-line semantic commit subject"
    field pr_body > "$work/body.md"
    [[ -s "$out/changes.patch" ]] || fail "a fix needs a non-empty changes.patch"
    # A retry adds a commit to an existing pull request, so it has no body to write.
    [[ -n "$retry" || -n "$(field pr_body)" ]] || fail "a fix needs pr_body"
    base=""
    if [[ -z "$retry" ]]; then
      # One agent pull request per issue: a failing one is revised by the retry, not duplicated.
      open=$(gh api "repos/${repository}/pulls?state=open&per_page=100" --paginate \
        --jq '.[] | select(.head.ref | startswith("agent/issue-'"$issue"'-")) | .number')
      [[ -z "$open" ]] || fail "agent pull request #${open//$'\n'/, #} for issue ${issue} is still open"
      # A pull request the agent built on must still be at the head the sweep pinned.
      pin=$("$(dirname "$0")/check_bot_pr_pin.sh")
      # A pr-failure issue names a person's pull request: the agent worked on its pinned head, and
      # the fix becomes an agent branch from that head, proposed into the person's branch.
      base=$(sed -n 's/^base=//p' <<< "$pin")
    fi
    if [[ -n "$retry" ]]; then
      git fetch -q origin "+refs/heads/$PR_BRANCH:refs/remotes/origin/$PR_BRANCH"
      # PR_SHA is the head the agent worked on; a branch that moved since is not revised blind.
      [[ -z "${PR_SHA:-}" || $(git rev-parse "origin/$PR_BRANCH") == "$PR_SHA" ]] ||
        fail "origin/$PR_BRANCH is not at $PR_SHA any more"
      git checkout -q -B "$PR_BRANCH" "origin/$PR_BRANCH"
    elif [[ -n "$base" ]]; then
      head=$(sed -n 's/^head=//p' <<< "$pin")
      git fetch -q origin "+refs/heads/${base}:refs/remotes/origin/pinned"
      [[ $(git rev-parse origin/pinned) == "$head" ]] || fail "${base} is not at ${head} any more"
      git checkout -q --detach "$head"
    fi
    git apply --index "$out/changes.patch"
    # --no-renames lists both sides of a rename, so a file cannot leave or enter by one.
    # The one shared file a fix may change is .grype.yaml, and only to add pinned ignores.
    outside=$(git diff --cached --name-only --no-renames | grep -Ev '^((images|packages|patched)/|\.grype\.yaml$)' || true)
    [[ -z "$outside" ]] || fail "the patch changes files outside images/, packages/ and patched/: ${outside//$'\n'/ }"
    if ! git diff --cached --quiet -- .grype.yaml; then
      python3 "$(dirname "$0")/check_grype_additions.py" <(git show HEAD:.grype.yaml) .grype.yaml ||
        fail "the .grype.yaml change is refused"
    fi
    if [[ -n "$base" ]]; then
      # A proposal into a person's branch stays inside the image directories their pull request changes.
      scope=$(gh api --paginate "repos/${repository}/pulls/$(sed -n 's/^pr=//p' <<< "$pin")/files?per_page=100" \
        --jq '.[].filename | select(test("^(images|packages|patched)/[^/]+/")) | split("/")[:2] | join("/")' | sort -u)
      outside=$(git diff --cached --name-only --no-renames | cut -d/ -f1-2 | grep -Fvx -f <(printf '%s\n' "$scope") || true)
      [[ -z "$outside" ]] || fail "the patch changes directories the pull request does not: ${outside//$'\n'/ }"
    fi
    if git diff --cached --no-renames --raw | grep -Eq '^:[0-7]+ 120000 '; then
      fail "the patch adds a symbolic link"
    fi
    if [[ -n "$retry" ]]; then
      branch=$PR_BRANCH
    else
      branch="agent/issue-${issue}-${run_id}"
      git checkout -q -b "$branch"
    fi
    # The trailer keeps a review revision out of the build retry's count of attempts.
    git commit -q -m "$title" ${review:+-m "Agent-Review: true"}
    # The pull request may have closed while the patch was checked: ask again right before the push.
    if [[ -n "$retry" && $(gh api "repos/${repository}/pulls/${retry}" --jq .state) != open ]]; then
      printf 'pull request #%s closed before the push, so the retry publishes nothing\n' "$retry"
      exit 0
    fi
    # The pull request may have moved while the patch was checked: pin it again right before the push.
    [[ -n "$retry" ]] || "$(dirname "$0")/check_bot_pr_pin.sh" > /dev/null
    # The marker comment goes first, so a revision that fails later still counts.
    [[ -z "$review" ]] || gh pr comment "$retry" --repo "$repository" --body-file "$work/comment.md"
    git push -q origin "$branch"
    if [[ -n "$retry" ]]; then
      # The commit is pushed: the comment below is only a notice, see the end of the script.
      printf '\nPull request #%s was revised with a new commit.\n' "$retry" >> "$work/comment.md"
    else
      if [[ -n "$base" ]]; then
        # Nothing is pushed to or merged into the person's branch: they merge the proposal themselves.
        url=$(gh pr create --repo "$repository" --base "$base" --head "$branch" --title "$title" --body-file "$work/body.md")
        printf 'The maintenance agent proposes a fix for the failing checks tracked in #%s: %s. Merge it into this branch if it is right.\n' \
          "$issue" "$url" > "$work/proposal.md"
        gh pr comment "$(sed -n 's/^pr=//p' <<< "$pin")" --repo "$repository" --body-file "$work/proposal.md"
      else
        url=$(gh pr create --repo "$repository" --head "$branch" --title "$title" --body-file "$work/body.md")
        gh pr merge "$url" --auto
      fi
      # A fix that follows an owner's `/agent` answer ends the wait for an owner.
      gh issue edit "$issue" --repo "$repository" --remove-label needs-owner
      printf '\nPull request: %s\n' "$url" >> "$work/comment.md"
    fi
    ;;
  blocked)
    field blocked_body > "$work/body.md"
    grep -Eq '<!-- recheck-after: [0-9]{4}-[0-9]{2}-[0-9]{2} -->' "$work/body.md" ||
      fail "blocked_body needs a recheck-after line"
    existing=$(field blocked_issue)
    if [[ -n "$existing" ]]; then
      [[ "$existing" =~ ^[1-9][0-9]*$ ]] || fail "blocked_issue is not an issue number"
      gh issue view "$existing" --repo "$repository" --json state,labels --jq '
        .state == "OPEN" and any(.labels[]; .name == "blocked-upstream")
      ' | grep -Fxq true || fail "blocked_issue is not an open blocked-upstream issue"
      # The new body carries a new date, so the issue can be flagged again later.
      gh issue edit "$existing" --repo "$repository" --body-file "$work/body.md" --remove-label recheck-due
      close_pr
      url="#${existing}"
    else
      title=$(field blocked_title)
      [[ "$title" != *$'\n'* && "$title" =~ ^.{10,150}$ ]] || fail "blocked_title must be one line of 10 to 150 characters"
      url=$(gh issue create --repo "$repository" --label blocked-upstream --title "$title" --body-file "$work/body.md")
      close_pr
    fi
    printf '\nBlocked upstream: %s\n' "$url" >> "$work/comment.md"
    ;;
  owner)
    gh issue edit "$issue" --repo "$repository" --add-label needs-owner
    close_pr
    ;;
  pending)
    # An open pull request already carries the fix: comment only. On a review revision the
    # pull request stays as it is and only the replies are posted.
    [[ -z "$review" ]] || gh pr comment "$retry" --repo "$repository" --body-file "$work/comment.md"
    ;;
  rebuild)
    # A pipeline fault, not an image fault: rebuild the issue's own image from main,
    # unchanged and once per issue. The model decides only whether: the streams come
    # from the issue title and the build matrix, never from the outcome file.
    title=$(gh api "repos/${repository}/issues/${issue}" --jq .title)
    image=${title#Main build failing: }
    [[ "$image" != "$title" ]] || fail "only a main-failure issue of one image can be rebuilt"
    streams=$(python3 "$(dirname "$0")/gen_matrix.py" --all |
      jq -r --arg image "$image" '.include[] | select(.build_name == $image) | "\(.name)@\(.tag_version)"')
    [[ -n "$streams" ]] || fail "no enabled stream builds ${image}"
    # Only the app's own comments count, so nobody else can spend or fake the one rebuild.
    marked=$(gh api --paginate "repos/${repository}/issues/${issue}/comments" \
      --jq '.[] | select(.user.login == "tektum[bot]") | .body')
    if grep -Fq '<!-- agent-rebuild -->' <<<"$marked"; then
      # A second request means the fault came back.
      gh issue edit "$issue" --repo "$repository" --add-label needs-owner
      # The last outcome marker counts, so this run is recorded as an owner decision.
      printf '\nA rebuild was already tried for this issue, so it goes to an owner.\n<!-- agent-outcome: owner -->\n' >> "$work/comment.md"
    else
      # The marker is written first. A comment that fails stops here, and a dispatch
      # that fails leaves the marker, so neither can lead to a second rebuild.
      printf '\nRebuilding from main: %s\n<!-- agent-rebuild -->\n' "${streams//$'\n'/, }" >> "$work/comment.md"
      gh issue comment "$issue" --repo "$repository" --body-file "$work/comment.md"
      unstarted=""
      while IFS= read -r stream; do
        gh workflow run build.yaml --repo "$repository" --ref main -f "image=${stream}" || unstarted+=" ${stream}"
      done <<<"$streams"
      [[ -n "$unstarted" ]] || exit 0
      # The one rebuild is spent, so a stream that did not start goes to an owner.
      gh issue edit "$issue" --repo "$repository" --add-label needs-owner
      printf 'These rebuilds could not be started:%s\n' "$unstarted" > "$work/comment.md"
      gh issue comment "$issue" --repo "$repository" --body-file "$work/comment.md"
      fail "could not start the rebuild of:${unstarted}"
    fi
    ;;
esac

if [[ -n "$review" && ("$outcome" == fix || "$outcome" == pending) ]]; then
  # The comment is on the pull request. Each answered thread gets its reply, then is resolved.
  # Only a thread Shuni or Baz opened is resolved here; a person resolves their own, so the
  # model cannot clear a maintainer's objection by arguing with it.
  answer() {
    local thread opener
    thread=$(jq -r ".replies[$1].thread" "$out/outcome.json")
    # shellcheck disable=SC2016 # GraphQL variables, not shell
    gh api graphql -f id="$thread" -f body="$(jq -r ".replies[$1].body" "$out/outcome.json")" -f query='mutation($id: ID!, $body: String!) { addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $id, body: $body}) { comment { id } } }' > /dev/null || return 1
    # shellcheck disable=SC2016
    opener=$(gh api graphql -f id="$thread" -f query='query($id: ID!) { node(id: $id) { ... on PullRequestReviewThread { comments(first: 1) { nodes { author { __typename login } } } } } }' \
      --jq '.data.node.comments.nodes[0].author | "\(.__typename) \(.login)"') || return 1
    [[ "$opener" == "Bot shuni-bot" || "$opener" == "Bot baz-reviewer" ]] || return 0
    # shellcheck disable=SC2016
    gh api graphql -f id="$thread" -f query='mutation($id: ID!) { resolveReviewThread(input: {threadId: $id}) { thread { id } } }' > /dev/null
  }
  # One failed call does not stop the others; the run still fails, naming what is left open.
  # set -e does not apply inside a function called from ||, hence the explicit returns.
  unanswered=""
  for i in $(jq '.replies | keys[]' "$out/outcome.json"); do
    (answer "$i") || unanswered+=" $(jq -r ".replies[$i].thread" "$out/outcome.json")"
  done
  [[ -z "$unanswered" ]] || fail "could not answer or resolve review threads:${unanswered}"
elif [[ -n "$retry" && "$outcome" == fix ]]; then
  gh issue comment "$issue" --repo "$repository" --body-file "$work/comment.md" ||
    printf 'warning: the issue comment failed after the retry was pushed\n' >&2
else
  gh issue comment "$issue" --repo "$repository" --body-file "$work/comment.md"
fi
