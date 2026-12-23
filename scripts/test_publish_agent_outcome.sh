#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin" "$work/out"

cat > "$work/bin/gh" <<'EOF'
#!/bin/bash
set -euo pipefail
# Only writes are logged: `gh api` is used for reads alone, except the GraphQL mutations.
[[ "$1" == api && ("$2" != graphql || "$*" != *mutation*) ]] || printf '%s\n' "$*" >> "$GH_LOG"
[[ "$1 $2" != "${GH_FAIL:-}" ]] || exit 1
case "$1 $2" in
  "pr create") printf 'https://example.test/pull/7\n' ;;
  "issue create") printf 'https://example.test/issues/9\n' ;;
  "issue view") printf '%s\n' "${GH_ISSUE_OK:-true}" ;;
  "api --paginate") [[ "$3" == *"/files?"* ]] && jq -r "${@: -1}" <<<"${GH_FILES:-[]}" || jq -r "${@: -1}" <<<"${GH_COMMENTS:-[]}" ;;
  "api repos/owner/repo/pulls?"*) jq -r "${@: -1}" <<<"${GH_OPEN_PULLS:-[]}" ;;
  # GH_PULL is the bot pull request a bot-pr-failure issue names, GH_PULL_LATER what later reads
  # see; otherwise only a state is read.
  "api repos/owner/repo/collaborators/"*) printf '%s\n' "${GH_PERMISSION:-write}" ;;
  "api repos/owner/repo/pulls/"*)
    if [[ -n "${GH_PULL_LATER:-}" && -e "$GH_LOG.read" ]]; then jq -r "${@: -1}" <<<"$GH_PULL_LATER"
    elif [[ -n "${GH_PULL:-}" ]]; then touch "$GH_LOG.read"; jq -r "${@: -1}" <<<"$GH_PULL"
    else printf '%s\n' "${GH_PR_STATE:-open}"; fi ;;
  "api repos/owner/repo/issues/42")
    issue=${GH_ISSUE:-$(jq -n --arg t "${GH_TITLE:-Main build failing: demo-jre}" '{title: $t, labels: []}')}
    jq -r "${@: -1}" <<<"$issue" ;;
  "workflow run") [[ "$*" != *"${GH_FAIL_STREAM:-none}"* ]] || exit 1 ;;
  # The opener of a review thread: Shuni opened PRRT_a and PRRT_b, a person PRRT_p.
  "api graphql") [[ "$*" == *mutation* ]] || { [[ "$4" == id=PRRT_p ]] && printf 'User maintainer\n' || printf 'Bot shuni-bot\n'; } ;;
  "issue comment" | "pr comment") cp "${@: -1}" "$GH_COMMENT" ;;
esac
EOF
# The build matrix: one image with a flavor, and one image with two version directories.
# Any other script runs on the real interpreter.
real_python=$(python3 -c 'import sys; print(sys.executable)')
cat > "$work/bin/python3" <<EOF
#!/bin/bash
[[ "\$1" == */gen_matrix.py ]] || exec "$real_python" "\$@"
[[ "\$2" == --all ]] || exit 1
printf '%s\n' '{"include":[
  {"build_name":"demo","name":"demo","tag_version":"25"},
  {"build_name":"demo-jre","name":"demo","tag_version":"25-jre"},
  {"build_name":"multi","name":"multi","tag_version":"1"},
  {"build_name":"multi","name":"multi","tag_version":"2"}]}'
EOF
chmod +x "$work/bin/gh" "$work/bin/python3"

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
  printf 'ignore:\n  - vulnerability: CVE-2025-1\n    package:\n      name: zlib\n      version: 1.3.2-r3\n      type: apk\n    reason: Wrong match.\n' > .grype.yaml
  git add -A
  git commit -q -m seed
  git push -q "$work/remote.git" HEAD:main
)

# patch NAME COMMAND...: record the diff COMMAND makes in a scratch clone of PATCH_BASE (default main).
patch() {
  rm -rf "$work/edit"
  git clone -q --branch "${PATCH_BASE:-main}" "$work/remote.git" "$work/edit" 2>/dev/null
  (cd "$work/edit" && "${@:2}" && git add -A && git diff --cached --binary) > "$work/$1.patch"
}

publish() {
  rm -rf "$work/repo"
  git clone -q --branch main "$work/remote.git" "$work/repo" 2>/dev/null
  : > "$GH_LOG"
  rm -f "$GH_COMMENT" "$GH_LOG.read"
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
grep -Fxq 'issue edit 42 --repo owner/repo --remove-label needs-owner' "$GH_LOG"
grep -Fq 'Pull request: https://example.test/pull/7' "$GH_COMMENT"
git -C "$work/remote.git" branch -q -D agent/issue-42-1001

# An open agent pull request of the issue blocks a second one; another issue's does not.
GH_OPEN_PULLS='[{"number":5,"head":{"ref":"agent/issue-42-900"}}]' \
  rejected "a second agent pull request" "agent pull request #5 for issue 42 is still open"
GH_OPEN_PULLS='[{"number":6,"head":{"ref":"agent/issue-420-900"}}]' publish
git -C "$work/remote.git" branch -q -D agent/issue-42-1001

# On a bot-pr-failure issue the bot pull request must still be at the head the sweep pinned and
# eligible to merge without a person (a bot enabled auto-merge); anything else publishes nothing.
pinned=0123456789abcdef0123456789abcdef01234567
export GH_ISSUE='{"user":{"login":"github-actions[bot]"},"title":"Bot pull request failing: #8","labels":[{"name":"bot-pr-failure"}],
  "body":"- Pull request: #8\n- Head: '"$pinned"'\n"}'
bot_pull() { jq -nc --arg sha "$1" --argjson auto "$2" '{state: "open", head: {sha: $sha}, auto_merge: $auto}'; }
GH_PULL=$(bot_pull "$pinned" '{"enabled_by":{"login":"renovate[bot]"}}') publish
git -C "$work/remote.git" branch -q -D agent/issue-42-1001
GH_PULL=$(bot_pull "${pinned/0/f}" '{"enabled_by":{"login":"renovate[bot]"}}') \
  rejected "a bot pull request that moved" "moved from the pinned head"
GH_PULL=$(bot_pull "$pinned" null) rejected "a major bump" "so a person reviews it"
# A bot pull request that moves while the patch is checked is caught right before the push.
GH_PULL=$(bot_pull "$pinned" '{"enabled_by":{"login":"renovate[bot]"}}') \
  GH_PULL_LATER=$(bot_pull "${pinned/0/f}" '{"enabled_by":{"login":"renovate[bot]"}}') \
  rejected "a bot pull request that moved during publish" "moved from the pinned head"
GH_PULL=$(bot_pull "$pinned" '{"enabled_by":{"login":"someone"}}') rejected "auto-merge a person enabled" "so a person reviews it"
GH_ISSUE=${GH_ISSUE/github-actions/someone} GH_PULL=$(bot_pull "$pinned" '{"enabled_by":{"login":"renovate[bot]"}}') \
  rejected "a hand-made tracking issue" "not opened by the sweep"

# On a pr-failure issue the fix is a new agent branch from the person's pinned head, proposed into
# their branch with a link on their pull request: their branch never moves and nothing auto-merges.
(
  cd "$work/seed"
  git checkout -q -b fix/person
  printf 'version: 5\n' > images/demo/melange.yaml
  git commit -qam person
  git push -q "$work/remote.git" fix/person
  git checkout -q -
)
person=$(git -C "$work/remote.git" rev-parse fix/person)
export GH_ISSUE='{"user":{"login":"github-actions[bot]"},"title":"Pull request failing: #8","labels":[{"name":"pr-failure"}],
  "body":"- Pull request: #8\n- Head: '"$person"'\n"}'
person_pull() { jq -nc --arg sha "$1" --arg repo "${2:-owner/repo}" '{state: "open", head: {sha: $sha, ref: "fix/person", repo: {full_name: $repo}}, auto_merge: null, user: {login: "maint"}}'; }
PATCH_BASE=fix/person patch person sed -i 's/5/6/' images/demo/melange.yaml
cp "$work/person.patch" "$work/out/changes.patch"
# The proposal may touch only the image directories the person's pull request changes.
GH_FILES='[{"filename":"images/other/apko.yaml"}]' GH_PULL=$(person_pull "$person") \
  rejected "a proposal outside the person's image directories" "directories the pull request does not: images/demo"
GH_PERMISSION=read GH_PULL=$(person_pull "$person") rejected "a person who lost write access" "maint, who opened #8, has no write access"
export GH_FILES='[{"filename":"images/demo/melange.yaml"},{"filename":"README.md"}]'
GH_PULL=$(person_pull "$person") publish
[[ $(git -C "$work/remote.git" rev-parse fix/person) == "$person" ]]
[[ $(git -C "$work/remote.git" rev-parse agent/issue-42-1001^) == "$person" ]]
[[ $(git -C "$work/remote.git" show agent/issue-42-1001:images/demo/melange.yaml) == "version: 6" ]]
grep -Fq 'pr create --repo owner/repo --base fix/person --head agent/issue-42-1001 --title fix(demo): bump to 2' "$GH_LOG"
grep -Fq 'pr comment 8 --repo owner/repo --body-file ' "$GH_LOG"
if grep -q '^pr merge' "$GH_LOG"; then
  printf 'auto-merge set on a pull request into a person'"'"'s branch\n' >&2
  exit 1
fi
grep -Fq 'Pull request: https://example.test/pull/7' "$GH_COMMENT"
git -C "$work/remote.git" branch -q -D agent/issue-42-1001
moved=ffffffffffffffffffffffffffffffffffffffff
GH_PULL=$(person_pull "$moved") rejected "a person's pull request that moved" "moved from the pinned head"
GH_PULL=$(person_pull "$person" fork/repo) rejected "a pull request from a fork" "is not a branch of owner/repo"
GH_PULL=$(person_pull "$person") GH_PULL_LATER=$(person_pull "$moved") \
  rejected "a person's pull request that moved during publish" "moved from the pinned head"
[[ $(git -C "$work/remote.git" rev-parse fix/person) == "$person" ]]
cp "$work/good.patch" "$work/out/changes.patch"
unset GH_ISSUE

# A patch that touches a shared file is refused, also when a rename moves it in or out.
patch shared sed -i 's/ok/pwned/' scripts/tool.sh
cp "$work/shared.patch" "$work/out/changes.patch"
rejected "shared file" "outside images/, packages/ and patched/: scripts/tool.sh"
patch moved git mv scripts/tool.sh images/demo/tool.sh
cp "$work/moved.patch" "$work/out/changes.patch"
rejected "rename out of scripts/" "outside images/, packages/ and patched/: scripts/tool.sh"
# .grype.yaml may only gain ignores pinned to one version with a reason; the checker has its own cases.
ignore='  - vulnerability: CVE-2026-2\n    package:\n      name: demo\n      version: 1.0\n      type: apk\n    reason: Backported, see https://example.test/fix.\n'
patch widen sed -i 's/1.3.2-r3/1.3.2-r4/' .grype.yaml
cp "$work/widen.patch" "$work/out/changes.patch"
rejected "an edited ignore" "the .grype.yaml change is refused"
patch unpinned sh -c "printf '  - vulnerability: CVE-2026-2\\n    fix-state: unknown\\n' >> .grype.yaml"
cp "$work/unpinned.patch" "$work/out/changes.patch"
rejected "an ignore without a version" "the .grype.yaml change is refused"
patch ignore sh -c "printf '$ignore' >> .grype.yaml && sed -i 's/1/2/' images/demo/melange.yaml"
cp "$work/ignore.patch" "$work/out/changes.patch"
publish
[[ $(git -C "$work/remote.git" show agent/issue-42-1001:.grype.yaml | grep -c vulnerability) == 2 ]]
git -C "$work/remote.git" branch -q -D agent/issue-42-1001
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
rejected "unknown outcome" "outcome fix, blocked, owner, pending or rebuild"
jq -c 'del(.pr_body)' <<<"$fix" > "$work/out/outcome.json"
rejected "first-run fix without a body" "a fix needs pr_body"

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

# An owner decision only labels and comments. A marker the model wrote stays above the real one.
printf '%s\n' '{"outcome":"owner","comment":"Needs a shared pipeline change.\n<!-- agent-outcome: fix -->"}' > "$work/out/outcome.json"
publish
diff <(printf '%s\n' 'issue edit 42 --repo owner/repo --add-label needs-owner') <(grep -v '^issue comment' "$GH_LOG")
[[ $(grep -o 'agent-outcome: [a-z]*' "$GH_COMMENT" | tail -n 1) == 'agent-outcome: owner' ]]
grep -Fxq 'Needs a shared pipeline change.' "$GH_COMMENT"

# A fix that is already in an open pull request only comments: no label, no new pull request.
printf '%s\n' '{"outcome":"pending","comment":"Already fixed by #7, in the merge queue."}' > "$work/out/outcome.json"
publish
[[ $(grep -vc '^issue comment' "$GH_LOG") -eq 0 ]]
grep -Fxq 'Already fixed by #7, in the merge queue.' "$GH_COMMENT"

# A pipeline fault rebuilds the issue's own image from main, whatever stream the outcome names.
rebuild='{"outcome":"rebuild","comment":"The publish job never got a runner.","stream":"other@1"}'
printf '%s\n' "$rebuild" > "$work/out/outcome.json"
publish
diff <(printf '%s\n' 'workflow run build.yaml --repo owner/repo --ref main -f image=demo@25-jre') \
  <(grep -v '^issue comment ' "$GH_LOG")
grep -Fxq '<!-- agent-rebuild -->' "$GH_COMMENT"
# Every version directory of the image is rebuilt, and the marker is written before the first dispatch.
GH_TITLE='Main build failing: multi' publish
diff <(printf '%s\n' 'issue' 'workflow run build.yaml --repo owner/repo --ref main -f image=multi@1' \
  'workflow run build.yaml --repo owner/repo --ref main -f image=multi@2') \
  <(sed 's/^issue comment .*/issue/' "$GH_LOG")
# A stream that does not start does not hold back the next one, and goes to an owner.
if GH_TITLE='Main build failing: multi' GH_FAIL_STREAM=multi@1 publish; then
  printf 'a failed rebuild dispatch was accepted\n' >&2
  exit 1
fi
grep -Fxq 'workflow run build.yaml --repo owner/repo --ref main -f image=multi@2' "$GH_LOG"
grep -Fxq 'issue edit 42 --repo owner/repo --add-label needs-owner' "$GH_LOG"
grep -Fq 'could not start the rebuild of: multi@1' "$work/stderr"
# A marker that somebody else wrote does not spend the one rebuild.
GH_COMMENTS='[{"user":{"login":"visitor"},"body":"<!-- agent-rebuild -->"}]' publish
grep -Fxq 'workflow run build.yaml --repo owner/repo --ref main -f image=demo@25-jre' "$GH_LOG"
# The second request goes to an owner and starts nothing.
GH_COMMENTS='[{"user":{"login":"tektum[bot]"},"body":"earlier\n<!-- agent-rebuild -->"}]' publish
diff <(printf '%s\n' 'issue edit 42 --repo owner/repo --add-label needs-owner') \
  <(grep -v '^issue comment ' "$GH_LOG")
if grep -Fq '<!-- agent-rebuild -->' "$GH_COMMENT"; then
  printf 'the owner hand-off repeated the rebuild marker\n' >&2
  exit 1
fi
[[ $(grep -o 'agent-outcome: [a-z]*' "$GH_COMMENT" | tail -n 1) == 'agent-outcome: owner' ]]
GH_TITLE='Blocked upstream: demo needs foo 2' rejected "rebuild of a blocked-upstream issue" "only a main-failure issue"
GH_TITLE='Main build failing: gone' rejected "rebuild of an image with no stream" "no enabled stream builds gone"

# A retry revises the pull request in place. The branch below stands for the pull request, number 7.
branch=agent/issue-42-1001
retry_env() { PR_NUMBER=7 PR_BRANCH=$branch "$@"; }

# retry_rejected MSG SUBSTR: a retry that fails must leave the branch where it was and write nothing.
retry_rejected() {
  local before
  before=$(git -C "$work/remote.git" rev-parse "$branch")
  if retry_env publish; then
    printf 'accepted: %s\n' "$1" >&2
    exit 1
  fi
  grep -Fq "$2" "$work/stderr"
  [[ ! -s "$GH_LOG" ]]
  [[ $(git -C "$work/remote.git" rev-parse "$branch") == "$before" ]]
}

# calls LINE PREFIX: the LINEth gh call starts with PREFIX.
calls() { [[ $(sed -n "$1p" "$GH_LOG") == "$2"* ]]; }

# A retry fix is a second commit on the existing branch: a fast-forward, with no new pull request.
# A retry fix carries only what the retry prompt asks for: no pr_body.
retryfix='{"outcome":"fix","comment":"Bumped demo.","pr_title":"fix(demo): bump to 2"}'
cp "$work/good.patch" "$work/out/changes.patch"
printf '%s\n' "$fix" > "$work/out/outcome.json"
publish
old=$(git -C "$work/remote.git" rev-parse "$branch")
PATCH_BASE=$branch patch retry sed -i 's/2/3/' images/demo/melange.yaml
cp "$work/retry.patch" "$work/out/changes.patch"
# A fix that only changes an image test may say so in its title.
jq -c '.pr_title = "test(demo): bump to 3"' <<<"$retryfix" > "$work/out/outcome.json"
RUN_ID=1002 retry_env publish
[[ $(git -C "$work/remote.git" rev-list --count "main..$branch") -eq 2 ]]
git -C "$work/remote.git" merge-base --is-ancestor "$old" "$branch"
[[ $(git -C "$work/remote.git" rev-parse "$branch^") == "$old" ]]
[[ $(git -C "$work/remote.git" log -1 --format=%s "$branch") == "test(demo): bump to 3" ]]
[[ $(git -C "$work/remote.git" show "$branch:images/demo/melange.yaml") == "version: 3" ]]
[[ $(git -C "$work/remote.git" branch --format='%(refname:short)' --list 'agent/*') == "$branch" ]]
[[ $(grep -vc '^issue comment' "$GH_LOG") -eq 0 ]]
grep -Fq 'revised' "$GH_COMMENT"

# A retry is refused, with the branch untouched and nothing written, when the patch leaves the image
# folders, does not apply to the branch tip, the outcome is pending, or the branch is not the issue's.
PATCH_BASE=$branch patch retryshared sed -i 's/ok/pwned/' scripts/tool.sh
cp "$work/retryshared.patch" "$work/out/changes.patch"
retry_rejected "retry shared file" "outside images/, packages/ and patched/: scripts/tool.sh"
cp "$work/good.patch" "$work/out/changes.patch"
retry_rejected "patch from the wrong base" "error:"
printf '%s\n' '{"outcome":"pending","comment":"Already fixed."}' > "$work/out/outcome.json"
retry_rejected "retry pending" "pending is not allowed on a retry"
printf '%s\n' "$rebuild" > "$work/out/outcome.json"
retry_rejected "retry rebuild" "rebuild is not allowed on a retry"
cp "$work/retry.patch" "$work/out/changes.patch"
jq -c '.pr_title = "fix(demo): bump to 4"' <<<"$retryfix" > "$work/out/outcome.json"

# A pull request closed while the retry ran is not revised: the branch stays and nothing is written.
before=$(git -C "$work/remote.git" rev-parse "$branch")
GH_PR_STATE=closed retry_env publish | grep -Fq 'pull request #7 is closed'
[[ $(git -C "$work/remote.git" rev-parse "$branch") == "$before" && ! -s "$GH_LOG" ]]

# PR_SHA pins the head the agent worked on: a branch that moved since is refused with nothing written.
PATCH_BASE=$branch patch pinned sed -i 's/3/4/' images/demo/melange.yaml
cp "$work/pinned.patch" "$work/out/changes.patch"
tip=$(git -C "$work/remote.git" rev-parse "$branch")
PR_SHA=$(git -C "$work/remote.git" rev-parse main) retry_rejected "retry on a moved branch" "is not at"
# The notice comes after the push: its failure must not fail a job whose commit is on the branch.
PR_SHA=$tip GH_FAIL='issue comment' retry_env publish
[[ $(git -C "$work/remote.git" rev-parse "$branch^") == "$tip" ]]
for bad in agent/issue-43-1001 main "agent/issue-42-1001;x" agent/issue-42-; do
  branch_before=$branch
  branch=$bad
  if retry_env publish; then
    printf 'accepted branch %s\n' "$bad" >&2
    exit 1
  fi
  grep -Fq 'PR_BRANCH is not an agent branch of issue 42' "$work/stderr"
  [[ ! -s "$GH_LOG" ]]
  branch=$branch_before
done
if PR_NUMBER=0 PR_BRANCH=$branch publish; then
  printf 'accepted pull request 0\n' >&2
  exit 1
fi
[[ ! -s "$GH_LOG" ]]

# A review revision comments on the pull request first, pushes its commit, then replies to and
# resolves each thread the gate checked.
review_env() { REVIEW_THREADS='PRRT_a PRRT_b' retry_env "$@"; }
PATCH_BASE=$branch patch review sed -i 's/4/5/' images/demo/melange.yaml
cp "$work/review.patch" "$work/out/changes.patch"
replies='[{"thread":"PRRT_a","body":"Bumped to 5."},{"thread":"PRRT_b","body":"Does not apply."}]'
jq -c --argjson r "$replies" '.pr_title = "fix(demo): bump to 5" | .replies = $r' <<<"$retryfix" > "$work/out/outcome.json"
before=$(git -C "$work/remote.git" rev-parse "$branch")
review_env publish
[[ $(git -C "$work/remote.git" rev-parse "$branch^") == "$before" ]]
# The trailer keeps the revision out of the build retry's count of attempts.
[[ $(git -C "$work/remote.git" log -1 --format=%B "$branch") == $'fix(demo): bump to 5\n\nAgent-Review: true' ]]
calls 1 'pr comment 7 --repo owner/repo --body-file'
calls 2 'api graphql -f id=PRRT_a -f body=Bumped to 5. -f query=mutation('
calls 3 'api graphql -f id=PRRT_a -f query=mutation('
calls 4 'api graphql -f id=PRRT_b -f body=Does not apply. -f query=mutation('
calls 5 'api graphql -f id=PRRT_b -f query=mutation('
[[ $(wc -l < "$GH_LOG") -eq 5 ]]
[[ $(grep -c 'addPullRequestReviewThreadReply(' "$GH_LOG") -eq 2 && $(grep -c 'resolveReviewThread(' "$GH_LOG") -eq 2 ]]
grep -Fxq '<!-- agent-review -->' "$GH_COMMENT"

# A thread the gate did not check (an untrusted reviewer's, or a resolved one) is refused, as is a
# thread answered twice, a revision without replies, and replies outside a review revision.
PATCH_BASE=$branch patch review2 sed -i 's/5/6/' images/demo/melange.yaml
cp "$work/review2.patch" "$work/out/changes.patch"
jq -c '.pr_title = "fix(demo): bump to 6" | .replies = [{thread: "PRRT_v", body: "Done."}]' <<<"$retryfix" > "$work/out/outcome.json"
REVIEW_THREADS='PRRT_a' retry_rejected "a reply to an unchecked thread" "replies may answer only the review threads"
jq -c '.replies = [{thread: "PRRT_a", body: "Done."}, {thread: "PRRT_a", body: "Again."}]' "$work/out/outcome.json" > "$work/out/outcome.json.new"
mv "$work/out/outcome.json.new" "$work/out/outcome.json"
REVIEW_THREADS='PRRT_a' retry_rejected "a thread answered twice" "each once"
jq -c 'del(.replies)' "$work/out/outcome.json" > "$work/out/outcome.json.new"
mv "$work/out/outcome.json.new" "$work/out/outcome.json"
REVIEW_THREADS='PRRT_a' retry_rejected "a revision without replies" "one reply per review thread"
jq -c '.replies = [{thread: "PRRT_a", body: "Done."}]' "$work/out/outcome.json" > "$work/out/outcome.json.new"
mv "$work/out/outcome.json.new" "$work/out/outcome.json"
REVIEW_THREADS='PRRT_a PRRT_b' retry_rejected "a thread left unanswered" "one reply per review thread"
jq -c '.replies = [{thread: "PRRT_a", body: "Done."}]' "$work/out/outcome.json" > "$work/out/outcome.json.new"
mv "$work/out/outcome.json.new" "$work/out/outcome.json"
retry_rejected "replies on a build retry" "replies are only allowed on a review revision"

# A revision that changes nothing only comments and answers.
# A failed reply does not stop the next thread's; the run still fails and names both.
printf '%s\n' '{"outcome":"pending","comment":"Nothing to change.","replies":[{"thread":"PRRT_a","body":"A."},{"thread":"PRRT_b","body":"B."}]}' \
  > "$work/out/outcome.json"
: > "$GH_LOG"
if GH_FAIL='api graphql' review_env publish; then printf 'a failed thread reply passed\n' >&2; exit 1; fi
grep -Fq 'could not answer or resolve review threads: PRRT_a PRRT_b' "$work/stderr"
[[ $(grep -c 'addPullRequestReviewThreadReply(' "$GH_LOG") -eq 2 ]]
# A thread a person opened gets its reply but stays open for that person to resolve.
printf '%s\n' '{"outcome":"pending","comment":"Nothing to change.","replies":[{"thread":"PRRT_b","body":"Intended."},{"thread":"PRRT_p","body":"Kept."}]}' \
  > "$work/out/outcome.json"
before=$(git -C "$work/remote.git" rev-parse "$branch")
REVIEW_THREADS='PRRT_b PRRT_p' retry_env publish
[[ $(git -C "$work/remote.git" rev-parse "$branch") == "$before" ]]
calls 1 'pr comment 7 --repo owner/repo --body-file'
calls 2 'api graphql -f id=PRRT_b -f body=Intended. -f query=mutation('
calls 3 'api graphql -f id=PRRT_b -f query=mutation('
calls 4 'api graphql -f id=PRRT_p -f body=Kept. -f query=mutation('
[[ $(wc -l < "$GH_LOG") -eq 4 ]]
grep -Fxq '<!-- agent-review -->' "$GH_COMMENT"

# A retry that gives up closes the pull request after validation and after the issue handoff.
printf '%s\n' "$blocked" | jq -c '.blocked_body = "cause"' > "$work/out/outcome.json"
retry_rejected "retry blocked without a date" "recheck-after"
printf '%s\n' "$blocked" > "$work/out/outcome.json"
retry_env publish
calls 1 'issue create --repo owner/repo --label blocked-upstream'
calls 2 'pr close 7 --repo owner/repo --comment '
calls 3 'issue comment 42'
[[ $(wc -l < "$GH_LOG") -eq 3 ]]
printf '%s\n' '{"outcome":"owner","comment":"Needs a shared pipeline change."}' > "$work/out/outcome.json"
retry_env publish
calls 1 'issue edit 42 --repo owner/repo --add-label needs-owner'
calls 2 'pr close 7 --repo owner/repo --comment '
calls 3 'issue comment 42'
[[ $(wc -l < "$GH_LOG") -eq 3 ]]
# A failed handoff leaves the pull request open for the escalation job.
if GH_FAIL='issue edit' retry_env publish; then
  printf 'continued after a failed handoff\n' >&2
  exit 1
fi
[[ $(grep -c '^pr close' "$GH_LOG") -eq 0 ]]
git -C "$work/remote.git" branch -q -D "$branch"

printf 'passed scripts/test_publish_agent_outcome.sh\n'
