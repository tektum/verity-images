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
case "$1 $2" in
  "issue view") json=$GH_ISSUE ;;
  "api repos/owner/repo/pulls?head=owner:"*) json=$GH_PULLS ;;
  "api repos/owner/repo/pulls/"*"/commits") json=$GH_COMMITS ;;
  "api repos/owner/repo/actions/runs?head_sha="*) json=$GH_RUNS ;;
  "api repos/owner/repo/actions/runs/"*"/jobs") json=$GH_JOBS ;;
  "api repos/owner/repo/check-runs/"*"/annotations") json=$GH_ANNOT ;;
  *) printf 'unexpected gh %s\n' "$*" >&2; exit 1 ;;
esac
printf '%s\n' "$json" | jq -r "$filter"
EOF
chmod +x "$work/bin/gh"

bot='"user":{"login":"tektum[bot]"},"author":{"login":"tektum[bot]"}'
reset() {
  export REPOSITORY=owner/repo HEAD_BRANCH=agent/issue-7-100 HEAD_SHA=bbb HEAD_REPOSITORY=owner/repo
  export RUN_ID=555 RUN_EVENT=pull_request CONCLUSION=failure
  export GH_ISSUE='{"state":"OPEN","labels":[{"name":"main-failure"}]}'
  export GH_PULLS='[{"number":9,"user":{"login":"tektum[bot]"},"head":{"sha":"bbb","repo":{"full_name":"owner/repo"}},"html_url":"https://github.com/owner/repo/pull/9"}]'
  export GH_COMMITS="[{\"sha\":\"aaa\",\"parents\":[{}],$bot}]"
  export GH_RUNS='{"workflow_runs":[
    {"name":"Lint","conclusion":"failure","html_url":"https://github.com/owner/repo/actions/runs/1"},
    {"name":"Build images","conclusion":"failure","html_url":"https://github.com/owner/repo/actions/runs/2"}]}'
  export GH_JOBS='{"jobs":[{"id":11,"conclusion":"cancelled"},{"id":12,"conclusion":"failure"}]}'
  export GH_ANNOT='[{"message":"The job has exceeded the maximum execution time of 1h0m0s"}]'
}

# route prints the outputs file; the case name is for failure messages.
route() {
  : > "$work/out"
  GITHUB_OUTPUT="$work/out" PATH="$work/bin:$PATH" "$root/scripts/route_agent_pr_failure.sh" > "$work/log"
}
expect() {
  grep -Fxq "$1" "$work/out" || { printf 'missing %s in:\n%s\n%s\n' "$1" "$(cat "$work/out")" "$(cat "$work/log")" >&2; exit 1; }
}
skipped() {
  route
  [[ "$(cat "$work/out")" == action=skip ]] || { printf 'expected skip, got:\n%s\n' "$(cat "$work/out")" >&2; exit 1; }
}

# One bot commit: retry.
reset
route
expect action=retry; expect issue=7; expect pr=9
expect second_run_url=https://github.com/owner/repo/actions/runs/555

# A merge commit by a person does not count as an attempt.
GH_COMMITS="[{\"sha\":\"aaa\",\"parents\":[{}],$bot},{\"sha\":\"mmm\",\"parents\":[{},{}],$bot},{\"sha\":\"hhh\",\"parents\":[{}],\"author\":{\"login\":\"person\"}}]"
route
expect action=retry

# Two bot commits: escalate with both run links.
reset
GH_COMMITS="[{\"sha\":\"aaa\",\"parents\":[{}],$bot},{\"sha\":\"bbb\",\"parents\":[{}],$bot}]"
route
expect action=escalate
expect first_run_url=https://github.com/owner/repo/actions/runs/2
expect second_run_url=https://github.com/owner/repo/actions/runs/555

# No first run found: the first link falls back to the pull request.
GH_RUNS='{"workflow_runs":[]}'
route
expect first_run_url=https://github.com/owner/repo/pull/9

# A cancelled run counts only with a job timeout annotation.
reset
CONCLUSION=cancelled
route
expect action=retry
GH_ANNOT='[{"message":"Canceling since a higher priority waiting request exists"}]'
skipped

# Everything else is skipped.
reset; CONCLUSION=startup_failure; skipped
reset; CONCLUSION=success; skipped
reset; HEAD_REPOSITORY=fork/repo; skipped
reset; RUN_EVENT=push; skipped
reset; HEAD_BRANCH=feature/x; skipped
reset; HEAD_BRANCH=agent/issue-7-100-extra; skipped
reset; GH_PULLS='[]'; skipped
reset; GH_PULLS=${GH_PULLS/tektum\[bot\]/someone}; skipped
reset; HEAD_SHA=ccc; skipped
reset; GH_ISSUE='{"state":"OPEN","labels":[{"name":"main-failure"},{"name":"needs-owner"}]}'; skipped
reset; GH_ISSUE='{"state":"CLOSED","labels":[{"name":"main-failure"}]}'; skipped
reset; GH_ISSUE='{"state":"OPEN","labels":[{"name":"bug"}]}'; skipped
reset; GH_COMMITS='[]'; skipped

printf 'passed scripts/test_route_agent_pr_failure.sh\n'
