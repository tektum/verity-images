#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"

# gh shim: answers each read from a GH_* variable and applies the real --jq filter.
cat > "$work/bin/gh" <<'EOF'
#!/bin/bash
set -euo pipefail
args=("$@")
filter=""
for i in "${!args[@]}"; do
  if [[ "${args[i]}" == --jq ]]; then filter=${args[i + 1]}; fi
done
if [[ -n "${GH_FAIL:-}" && "$*" == *"$GH_FAIL"* ]]; then printf 'gh failed\n' >&2; exit 1; fi
case "$1 $2" in
  "issue view") json=$GH_ISSUE ;;
  "api repos/owner/repo/pulls/9") json=$GH_PULL ;;
  "api graphql") json=$GH_THREADS ;;
  "api repos/owner/repo/collaborators/"*)
    login=${2#repos/owner/repo/collaborators/}
    login=${login%/permission}
    printf '%s\n' "$login" >> "$GH_ASKED"
    json=$(jq -nc --arg p "$(jq -r --arg l "$login" '.[$l] // "read"' <<< "$GH_PERMISSIONS")" '{permission: $p}') ;;
  "api --paginate") json=$GH_COMMENTS ;;
  *) printf 'unexpected gh %s\n' "$*" >&2; exit 1 ;;
esac
printf '%s\n' "$json" | jq -r "$filter"
EOF
chmod +x "$work/bin/gh"

sha=0123456789abcdef0123456789abcdef01234567
# thread ID RESOLVED AUTHOR...: a review thread; an author is "Bot:name" or "User:name".
thread() {
  local id=$1 resolved=$2
  shift 2
  jq -nc --arg id "$id" --argjson resolved "$resolved" --args \
    '{id: $id, isResolved: $resolved, comments: {nodes: [$ARGS.positional[] | split(":") |
      {author: {__typename: .[0], login: .[1]}}]}}' "$@"
}
threads() {
  jq -nc '{data: {repository: {pullRequest: {reviewThreads: {nodes: $ARGS.positional}}}}}' --jsonargs "$@"
}
marker() {
  jq -nc --argjson n "$1" '[range($n) | {user: {login: "tektum[bot]"}, body: "Revised.\n<!-- agent-review -->"}]'
}
reset() {
  export REPOSITORY=owner/repo PR_NUMBER=9 REVIEWER='shuni-bot[bot]' ISSUE='' GITHUB_RUN_ID=777
  export GH_PULL="{\"state\":\"open\",\"head\":{\"ref\":\"agent/issue-7-100\",\"sha\":\"$sha\",\"repo\":{\"full_name\":\"owner/repo\"}},\"user\":{\"login\":\"tektum[bot]\"}}"
  export GH_ISSUE='{"state":"OPEN","labels":[{"name":"main-failure"}]}'
  GH_THREADS=$(threads "$(thread PRRT_a false Bot:shuni-bot)" "$(thread PRRT_done true Bot:baz-reviewer)")
  export GH_THREADS
  export GH_PERMISSIONS='{"maintainer":"write","admin1":"admin"}'
  GH_COMMENTS=$(marker 0)
  export GH_COMMENTS
  export GH_FAIL=''
}

route() {
  : > "$work/out"
  : > "$work/asked"
  GH_ASKED="$work/asked" GITHUB_OUTPUT="$work/out" PATH="$work/bin:$PATH" \
    "$root/scripts/route_agent_pr_review.sh" > "$work/log"
}
expect() {
  grep -Fxq "$1" "$work/out" || { printf 'missing %s in:\n%s\n%s\n' "$1" "$(cat "$work/out")" "$(cat "$work/log")" >&2; exit 1; }
}
skipped() {
  route
  [[ "$(cat "$work/out")" == action=skip ]] || { printf 'expected skip, got:\n%s\n' "$(cat "$work/out")" >&2; exit 1; }
}

# A trusted review with an unresolved thread starts a revision of that thread only. The person who
# replied in it has no write access, so the agent is not told to read them.
reset
route
expect action=review; expect issue=7; expect pr=9
expect pr_branch=agent/issue-7-100; expect pr_sha=$sha
expect threads=PRRT_a; expect 'reviewers=shuni-bot[bot]'

# A person with write access is trusted, as reviewer and as thread opener; an app is never asked.
reset
REVIEWER=maintainer
GH_THREADS=$(threads "$(thread PRRT_m false User:maintainer)" "$(thread PRRT_b false Bot:baz-reviewer User:admin1)")
route
expect action=review; expect 'threads=PRRT_m PRRT_b'
[[ $(sed -n 's/^reviewers=//p' "$work/out" | tr ' ' '\n' | sort | paste -sd' ') == 'admin1 baz-reviewer[bot] maintainer' ]]
if grep -F '[bot]' "$work/asked"; then printf 'asked the permission of an app\n' >&2; exit 1; fi

# A thread an untrusted account opened is ignored, even when it is the only one; so is a person
# named like a trusted app.
reset
GH_THREADS=$(threads "$(thread PRRT_v false User:visitor)" "$(thread PRRT_s false User:shuni-bot)" "$(thread PRRT_o false Bot:other)")
skipped
reset
GH_THREADS=$(threads "$(thread PRRT_v false User:visitor)" "$(thread PRRT_a false Bot:shuni-bot)")
route
expect threads=PRRT_a
# A trusted thread an untrusted account replied in waits for a person: the reply could steer the model.
reset
GH_THREADS=$(threads "$(thread PRRT_x false Bot:shuni-bot User:visitor)" "$(thread PRRT_a false Bot:shuni-bot Bot:tektum User:maintainer)")
route
expect threads=PRRT_a
grep -Fq 'thread PRRT_x has a comment by visitor, so a person takes it' "$work/log"

# A review from an untrusted account starts nothing, even with trusted threads open.
reset; REVIEWER=visitor; skipped
reset; REVIEWER='tektum[bot]'; skipped

# A review that leaves only resolved threads does nothing, nor does one whose open threads the
# agent answered last: they wait for their opener.
reset
GH_THREADS=$(threads "$(thread PRRT_done true Bot:shuni-bot)")
skipped
reset
REVIEWER=maintainer
GH_THREADS=$(threads "$(thread PRRT_m false User:maintainer Bot:tektum)" "$(thread PRRT_b false Bot:shuni-bot Bot:tektum User:maintainer)")
route
expect threads=PRRT_b

# Three revisions so far: the fourth review escalates instead of running. Markers somebody else
# wrote do not count.
reset
GH_COMMENTS=$(marker 2)
route
expect action=review
GH_COMMENTS=$(jq -c '. + [{user: {login: "visitor"}, body: "<!-- agent-review -->"}]' <<< "$(marker 2)")
route
expect action=review
GH_COMMENTS=$(marker 3)
route
expect action=escalate; expect issue=7; expect pr=9
expect second_run_url=https://github.com/owner/repo/actions/runs/777
expect 'reason=Reviewers still have unresolved threads after 3 agent revisions'
if grep -q '^threads=' "$work/out"; then printf 'escalation named threads\n' >&2; exit 1; fi

# The gate checks the dispatched issue: another issue's pull request is skipped.
reset; REVIEWER=''; ISSUE=7; route; expect action=review
reset; REVIEWER=''; ISSUE=8; skipped

# Everything else is skipped.
reset; PR_NUMBER=x; skipped
reset; GH_PULL=${GH_PULL/open/closed}; skipped
reset; GH_PULL=${GH_PULL/tektum\[bot\]/someone}; skipped
reset; GH_PULL=${GH_PULL/owner\/repo/fork\/repo}; skipped
reset; GH_PULL=${GH_PULL/agent\/issue-7-100/feature\/x}; skipped
reset; GH_ISSUE='{"state":"OPEN","labels":[{"name":"needs-owner"}]}'; skipped
reset; GH_ISSUE='{"state":"CLOSED","labels":[]}'; skipped
reset; GH_THREADS=$(threads "$(thread 'PRRT_a;x' false Bot:shuni-bot)"); skipped

# A gh read that fails fails the script and writes no action, instead of reading as a skip.
route_fails() {
  if route 2>/dev/null; then
    printf 'routed although gh %s failed\n' "$GH_FAIL" >&2
    exit 1
  fi
  [[ ! -s "$work/out" ]]
}
reset; GH_FAIL='pulls/9'; route_fails
reset; GH_FAIL='issue view'; route_fails
reset; GH_FAIL='graphql'; route_fails
reset; REVIEWER=maintainer; GH_FAIL='collaborators'; route_fails
reset; GH_FAIL='/comments'; route_fails

printf 'passed scripts/test_route_agent_pr_review.sh\n'
