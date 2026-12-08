#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin" "$work/out"

cat > "$work/bin/gh" <<'EOF'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >> "$GH_LOG"
case "$1 $2" in
  "pr create") printf 'https://example.test/pull/7\n' ;;
  "issue create") printf 'https://example.test/issues/9\n' ;;
  "issue view") printf '%s\n' "${GH_ISSUE_OK:-true}" ;;
  "issue comment") cp "${@: -1}" "$GH_COMMENT" ;;
esac
EOF
chmod +x "$work/bin/gh"

export GH_LOG="$work/gh.log" GH_COMMENT="$work/comment.md"
export REPOSITORY=owner/repo ISSUE=42 RUN_ID=1001
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.test
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.test

# Each case starts from a fresh clone of a remote that holds one image and one script.
git init -q --bare "$work/remote.git"
git init -q "$work/seed"
(
  cd "$work/seed"
  mkdir -p images/demo scripts
  printf 'version: 1\n' > images/demo/melange.yaml
  printf 'echo ok\n' > scripts/tool.sh
  git add -A
  git commit -q -m seed
  git push -q "$work/remote.git" HEAD:main
)

# patch NAME COMMAND...: record the diff COMMAND makes in a scratch clone.
patch() {
  rm -rf "$work/edit"
  git clone -q --branch main "$work/remote.git" "$work/edit" 2>/dev/null
  (cd "$work/edit" && "${@:2}" && git add -A && git diff --cached --binary) > "$work/$1.patch"
}

publish() {
  rm -rf "$work/repo"
  git clone -q --branch main "$work/remote.git" "$work/repo" 2>/dev/null
  : > "$GH_LOG"
  rm -f "$GH_COMMENT"
  (cd "$work/repo" && PATH="$work/bin:$PATH" "$root/scripts/publish_agent_outcome.sh" "$work/out" 2> "$work/stderr")
}

rejected() {
  if publish; then
    printf 'accepted: %s\n' "$1" >&2
    exit 1
  fi
  grep -Fq "$2" "$work/stderr"
  # A rejected outcome writes nothing: no branch, pull request, issue, label or comment.
  [[ ! -s "$GH_LOG" ]]
  [[ -z $(git -C "$work/remote.git" branch --list 'agent/*') ]]
}

fix='{"outcome":"fix","comment":"Bumped demo.","pr_title":"fix(demo): bump to 2","pr_body":"## Problem\nold"}'

# An image-local fix becomes one commit on an agent branch and a pull request with auto-merge.
patch good sed -i 's/1/2/' images/demo/melange.yaml
cp "$work/good.patch" "$work/out/changes.patch"
printf '%s\n' "$fix" > "$work/out/outcome.json"
publish
[[ $(git -C "$work/remote.git" log -1 --format=%s agent/issue-42-1001) == "fix(demo): bump to 2" ]]
[[ $(git -C "$work/remote.git" show agent/issue-42-1001:images/demo/melange.yaml) == "version: 2" ]]
grep -Fq 'pr create --repo owner/repo --head agent/issue-42-1001 --title fix(demo): bump to 2' "$GH_LOG"
grep -Fxq 'pr merge https://example.test/pull/7 --auto' "$GH_LOG"
grep -Fq 'Pull request: https://example.test/pull/7' "$GH_COMMENT"
git -C "$work/remote.git" branch -q -D agent/issue-42-1001

# A patch that touches a shared file is refused, also when a rename moves it in or out.
patch shared sed -i 's/ok/pwned/' scripts/tool.sh
cp "$work/shared.patch" "$work/out/changes.patch"
rejected "shared file" "outside images/, packages/ and patched/: scripts/tool.sh"
patch moved git mv scripts/tool.sh images/demo/tool.sh
cp "$work/moved.patch" "$work/out/changes.patch"
rejected "rename out of scripts/" "outside images/, packages/ and patched/: scripts/tool.sh"
patch link ln -s /etc/passwd images/demo/link
cp "$work/link.patch" "$work/out/changes.patch"
rejected "symbolic link" "adds a symbolic link"

# The title must be a one-line semantic subject, and the outcome a known one.
cp "$work/good.patch" "$work/out/changes.patch"
jq -c '.pr_title = "update stuff"' <<<"$fix" > "$work/out/outcome.json"
rejected "free-form title" "semantic commit subject"
jq -c '.pr_title = "fix(demo): a\nb"' <<<"$fix" > "$work/out/outcome.json"
rejected "two-line title" "semantic commit subject"
printf '%s\n' '{"outcome":"merge","comment":"x"}' > "$work/out/outcome.json"
rejected "unknown outcome" "outcome fix, blocked, owner or pending"

# A blocked outcome needs a recheck date, then opens one labelled issue.
blocked='{"outcome":"blocked","comment":"Waits on upstream.","blocked_title":"Blocked upstream: demo needs foo 2","blocked_body":"cause\n<!-- recheck-after: 2026-12-20 -->"}'
jq -c '.blocked_body = "cause"' <<<"$blocked" > "$work/out/outcome.json"
rejected "blocked without a date" "recheck-after"
printf '%s\n' "$blocked" > "$work/out/outcome.json"
publish
grep -Fq 'issue create --repo owner/repo --label blocked-upstream --title Blocked upstream: demo needs foo 2' "$GH_LOG"
grep -Fq 'Blocked upstream: https://example.test/issues/9' "$GH_COMMENT"

# It updates an existing issue only when that issue is an open blocked-upstream one.
jq -c '.blocked_issue = 77' <<<"$blocked" > "$work/out/outcome.json"
publish
grep -Eq '^issue edit 77 --repo owner/repo --body-file \S+ --remove-label recheck-due$' "$GH_LOG"
if GH_ISSUE_OK=false publish; then
  printf 'edited an issue that is not blocked-upstream\n' >&2
  exit 1
fi
[[ $(grep -c 'issue edit' "$GH_LOG") -eq 0 ]]

# An owner decision only labels and comments.
printf '%s\n' '{"outcome":"owner","comment":"Needs a shared pipeline change."}' > "$work/out/outcome.json"
publish
diff <(printf '%s\n' 'issue edit 42 --repo owner/repo --add-label needs-owner') <(grep -v '^issue comment' "$GH_LOG")
grep -Fxq 'Needs a shared pipeline change.' "$GH_COMMENT"

# A fix that is already in an open pull request only comments: no label, no new pull request.
printf '%s\n' '{"outcome":"pending","comment":"Already fixed by #7, in the merge queue."}' > "$work/out/outcome.json"
publish
[[ $(grep -vc '^issue comment' "$GH_LOG") -eq 0 ]]
grep -Fxq 'Already fixed by #7, in the merge queue.' "$GH_COMMENT"

printf 'passed scripts/test_publish_agent_outcome.sh\n'
