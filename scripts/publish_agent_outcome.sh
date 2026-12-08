#!/bin/bash
# Publish what the maintenance agent proposed. The agent has no write access: it
# leaves an outcome.json and, for a fix, a changes.patch. This script, which runs
# without any model in the loop, checks them and performs the one allowed action.
#
# usage: REPOSITORY=owner/repo ISSUE=N RUN_ID=N publish_agent_outcome.sh OUTPUT_DIR
set -euo pipefail

repository=${REPOSITORY:?REPOSITORY is required}
issue=${ISSUE:?ISSUE is required}
run_id=${RUN_ID:?RUN_ID is required}
out=${1:?usage: publish_agent_outcome.sh OUTPUT_DIR}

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
  (.outcome == "fix" or .outcome == "blocked" or .outcome == "owner" or .outcome == "pending") and
  (.comment | type == "string" and length > 0 and length < 60000)
' "$out/outcome.json" >/dev/null || fail "outcome.json needs outcome fix, blocked, owner or pending and a comment"

outcome=$(field outcome)
field comment > "$work/comment.md"

case "$outcome" in
  fix)
    title=$(field pr_title)
    [[ "$title" != *$'\n'* && "$title" =~ ^(fix|feat|chore)\([a-z0-9./_-]+\):\ .{1,120}$ ]] ||
      fail "pr_title is not a one-line semantic commit subject"
    field pr_body > "$work/body.md"
    [[ -s "$work/body.md" && -s "$out/changes.patch" ]] || fail "a fix needs pr_body and a non-empty changes.patch"
    git apply --index "$out/changes.patch"
    # --no-renames lists both sides of a rename, so a file cannot leave or enter by one.
    outside=$(git diff --cached --name-only --no-renames | grep -Ev '^(images|packages|patched)/' || true)
    [[ -z "$outside" ]] || fail "the patch changes files outside images/, packages/ and patched/: ${outside//$'\n'/ }"
    if git diff --cached --no-renames --raw | grep -Eq '^:[0-7]+ 120000 '; then
      fail "the patch adds a symbolic link"
    fi
    branch="agent/issue-${issue}-${run_id}"
    git checkout -q -b "$branch"
    git commit -q -m "$title"
    git push -q origin "$branch"
    url=$(gh pr create --repo "$repository" --head "$branch" --title "$title" --body-file "$work/body.md")
    gh pr merge "$url" --auto
    printf '\nPull request: %s\n' "$url" >> "$work/comment.md"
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
      url="#${existing}"
    else
      title=$(field blocked_title)
      [[ "$title" != *$'\n'* && "$title" =~ ^.{10,150}$ ]] || fail "blocked_title must be one line of 10 to 150 characters"
      url=$(gh issue create --repo "$repository" --label blocked-upstream --title "$title" --body-file "$work/body.md")
    fi
    printf '\nBlocked upstream: %s\n' "$url" >> "$work/comment.md"
    ;;
  owner)
    gh issue edit "$issue" --repo "$repository" --add-label needs-owner
    ;;
  pending)
    # An open pull request already carries the fix: comment only.
    ;;
esac

gh issue comment "$issue" --repo "$repository" --body-file "$work/comment.md"
