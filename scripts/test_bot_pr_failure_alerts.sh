#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin" "$work/data"

# gh shim: reads come from JSON files in $DATA through the real --jq filter; writes are logged.
# Issues live in $DATA/issues.json, so an issue one sweep opens is seen by the next.
cat > "$work/bin/gh" <<'EOF'
#!/bin/bash
set -euo pipefail
args=("$@")
filter="."
url=""
for i in "${!args[@]}"; do
  [[ "${args[i]}" != --jq ]] || filter=${args[i + 1]}
  [[ "${args[i]}" != repos/* ]] || url=${args[i]}
done
read_json() { jq -c "$filter" "$DATA/$1" | jq -r 'if type == "string" then . else tojson end'; }
case "$1 $2" in
  "api "*)
    case "$url" in
      repos/owner/repo/issues\?*)
        labels=${url#*labels=}; labels=${labels%%&*}
        jq --arg labels "$labels" '[.[] | select(.state == "open" and
          ([.labels[].name] | contains($labels | split(","))))]' "$DATA/issues.json" > "$DATA/view.json"
        read_json view.json ;;
      repos/owner/repo/issues/*/comments*) n=${url#repos/owner/repo/issues/}; read_json "comments-${n%%/*}.json" ;;
      repos/owner/repo/pulls\?*) read_json pulls.json ;;
      repos/owner/repo/pulls/*/commits*) n=${url#repos/owner/repo/pulls/}; read_json "commits-${n%%/*}.json" ;;
      repos/owner/repo/pulls/*) read_json "pr-${url##*/}.json" ;;
      repos/owner/repo/commits/*/check-runs*) s=${url#repos/owner/repo/commits/}; read_json "checks-${s%%/*}.json" ;;
      repos/owner/repo/actions/workflows/agent.yaml/runs*) read_json runs.json ;;
      *) printf 'unexpected gh %s\n' "$*" >&2; exit 1 ;;
    esac ;;
  "issue create")
    printf '%s\n' "$*" >> "$GH_LOG"
    for i in "${!args[@]}"; do
      [[ "${args[i]}" != --title ]] || title=${args[i + 1]}
      [[ "${args[i]}" != --body-file ]] || cp "${args[i + 1]}" "$DATA/body.md"
    done
    number=$(jq '[.[].number, 100] | max + 1' "$DATA/issues.json")
    jq --argjson n "$number" --arg t "$title" \
      '. + [{number: $n, title: $t, state: "open", labels: [{name: "bot-pr-failure"}]}]' \
      "$DATA/issues.json" > "$DATA/next.json"
    mv "$DATA/next.json" "$DATA/issues.json"
    printf 'https://github.com/owner/repo/issues/%s\n' "$number" ;;
  "issue close")
    printf '%s\n' "$*" >> "$GH_LOG"
    jq --argjson n "$3" 'map(if .number == $n then .state = "closed" else . end)' \
      "$DATA/issues.json" > "$DATA/next.json"
    mv "$DATA/next.json" "$DATA/issues.json" ;;
  "workflow run")
    printf '%s\n' "$*" >> "$GH_LOG"
    [[ "$*" != *"issue=${GH_FAIL_DISPATCH:-none}" ]] || exit 1 ;;
  *) printf '%s\n' "$*" >> "$GH_LOG" ;;
esac
EOF
chmod +x "$work/bin/gh"

export DATA="$work/data" GH_LOG="$work/gh.log" REPOSITORY=owner/repo
# 2026-12-18T12:00:00Z
export NOW=1797595200
old=2026-12-18T05:00:00Z
fresh=2026-12-18T09:00:00Z
bot='"author":{"login":"github-actions[bot]"},"committer":{"login":"web-flow"},"commit":{"verification":{"verified":true}}'
person='"author":{"login":"someone"},"committer":{"login":"someone"},"commit":{"verification":{"verified":false}}'
# A person can set a bot's author email, which links the commit to the bot, but cannot get GitHub to sign it.
spoofed='"author":{"login":"github-actions[bot]"},"committer":{"login":"someone"},"commit":{"verification":{"verified":false}}'

# pull NUMBER BRANCH [AUTHOR]: one open pull request from this repository.
pull() {
  printf '{"number":%s,"draft":false,"user":{"login":"%s"},"head":{"ref":"%s","sha":"sha%s","repo":{"full_name":"owner/repo"}}}' \
    "$1" "${3:-github-actions[bot]}" "$2" "$1"
}
# checks SHA LINT BUILD APK [COMPLETED]: the gate check runs on a head; `pending` is in progress.
checks() {
  # An older failed lint run on the same head comes first: only the newest run of a name counts.
  local sha=$1 completed=${5:-$old} name conclusion
  local runs=('{"id":1,"name":"lint","status":"completed","conclusion":"failure","completed_at":"2026-12-01T00:00:00Z","html_url":"https://github.com/owner/repo/actions/runs/1/job/1"}')
  shift
  for name in lint build-gate apk-gate; do
    conclusion=$1; shift
    if [[ "$conclusion" == pending ]]; then
      runs+=("{\"id\":2,\"name\":\"$name\",\"status\":\"in_progress\",\"conclusion\":null,\"completed_at\":null,\"html_url\":\"https://github.com/owner/repo/actions/runs/9/job/1\"}")
    else
      runs+=("{\"id\":2,\"name\":\"$name\",\"status\":\"completed\",\"conclusion\":\"$conclusion\",\"completed_at\":\"$completed\",\"html_url\":\"https://github.com/owner/repo/actions/runs/5$name/job/1\"}")
    fi
  done
  local IFS=,
  printf '{"check_runs":[%s]}' "${runs[*]}" > "$DATA/checks-$sha.json"
}
reset() {
  rm -f "$DATA"/*
  printf '[]\n' > "$DATA/issues.json"
  printf '{"workflow_runs":[]}\n' > "$DATA/runs.json"
  printf '[]\n' > "$DATA/pulls.json"
}
sweep() {
  : > "$GH_LOG"
  PATH="$work/bin:$PATH" "$root/scripts/bot_pr_failure_alerts.sh" > "$work/out" 2> "$work/err" ||
    { cat "$work/out" "$work/err" >&2; return 1; }
}
dispatches() { grep -c '^workflow run agent.yaml' "$GH_LOG" || true; }
fail() { printf 'FAIL: %s\n' "$1" >&2; cat "$GH_LOG" "$work/out" >&2; exit 1; }

# A red apko-lock pull request older than six hours gets one issue and one dispatch.
reset
printf '[%s]\n' "$(pull 7 apko-lock/images-demo)" > "$DATA/pulls.json"
printf '[{"sha":"a",%s}]\n' "$bot" > "$DATA/commits-7.json"
checks sha7 success failure success
sweep
grep -Fxq 'label create bot-pr-failure --repo owner/repo --force --color D93F0B --description A bot pull request keeps failing its required checks' "$GH_LOG" ||
  fail "label not ensured"
grep -Fq 'issue create --repo owner/repo --label bot-pr-failure --title Bot pull request failing: #7' "$GH_LOG" || fail "no issue"
grep -Fxq 'workflow run agent.yaml --repo owner/repo --ref main -f issue=101' "$GH_LOG" || fail "no dispatch"
[[ $(dispatches) -eq 1 ]] || fail "dispatched more than once"
diff "$DATA/body.md" <(printf '%s\n' '- Pull request: #7' '- Branch: apko-lock/images-demo' '- Head: sha7' \
  '- Failing runs:' '  - https://github.com/owner/repo/actions/runs/5build-gate') || fail "issue body"

# A second sweep sees the open issue and its run: no new issue, no new dispatch.
printf '{"state":"open","merged_at":null,"head":{"sha":"sha7","ref":"apko-lock/images-demo"}}\n' > "$DATA/pr-7.json"
printf '[]\n' > "$DATA/comments-101.json"
printf '{"workflow_runs":[{"display_title":"Maintenance agent: #101","conclusion":"success"}]}\n' > "$DATA/runs.json"
sweep
[[ $(grep -c '^issue create' "$GH_LOG" || true) -eq 0 && $(dispatches) -eq 0 ]] || fail "second sweep duplicated"

# An issue with no run in 24 hours and no answer from the agent (a failed dispatch, a run that died)
# is dispatched again; an answered one or one waiting for an owner is not.
printf '{"workflow_runs":[]}\n' > "$DATA/runs.json"
sweep
diff <(grep '^workflow run' "$GH_LOG") <(printf 'workflow run agent.yaml --repo owner/repo --ref main -f issue=101\n') ||
  fail "unanswered issue not dispatched again"
printf '[{"user":{"login":"tektum[bot]"},"body":"Blocked upstream: #9"}]\n' > "$DATA/comments-101.json"
sweep
[[ $(dispatches) -eq 0 ]] || fail "answered issue dispatched again"
printf '[]\n' > "$DATA/comments-101.json"
jq 'map(.labels += [{name: "needs-owner"}])' "$DATA/issues.json" > "$DATA/x.json" && mv "$DATA/x.json" "$DATA/issues.json"
sweep
[[ $(dispatches) -eq 0 ]] || fail "needs-owner issue dispatched again"

# A green head closes the issue.
checks sha7 success success success
sweep
grep -Fq 'issue close 101 --repo owner/repo --reason completed --comment Closing: pull request #7 passes its required checks.' "$GH_LOG" ||
  fail "green did not close"
[[ $(dispatches) -eq 0 ]] || fail "dispatched after green"

# A merged or closed pull request closes its issue.
for state in '"closed","merged_at":"2026-12-18T10:00:00Z"' '"closed","merged_at":null'; do
  reset
  printf '[{"number":101,"title":"Bot pull request failing: #7","state":"open","labels":[{"name":"bot-pr-failure"}]}]\n' > "$DATA/issues.json"
  printf '{"state":%s,"head":{"sha":"sha7","ref":"apko-lock/images-demo"}}\n' "$state" > "$DATA/pr-7.json"
  printf '[]\n' > "$DATA/comments-101.json"
  sweep
  grep -Eq '^issue close 101 .*pull request #7 (merged|was closed)' "$GH_LOG" || fail "closed pull request kept the issue open"
  [[ $(grep -c '^pr close' "$GH_LOG" || true) -eq 0 ]] || fail "closed a closed pull request"
done

# A merged replacement from the agent closes the leftover bot pull request as superseded, then the issue.
reset
printf '[{"number":101,"title":"Bot pull request failing: #7","state":"open","labels":[{"name":"bot-pr-failure"},{"name":"needs-owner"}]}]\n' > "$DATA/issues.json"
printf '{"state":"open","merged_at":null,"head":{"sha":"sha7","ref":"apko-lock/images-demo"}}\n' > "$DATA/pr-7.json"
printf '[{"user":{"login":"someone"},"body":"Pull request: https://github.com/owner/repo/pull/30"},
  {"user":{"login":"tektum[bot]"},"body":"Fixed.\\n\\nPull request: https://github.com/owner/repo/pull/31\\n"}]\n' > "$DATA/comments-101.json"
printf '{"number":31,"merged_at":"2026-12-18T10:00:00Z","head":{"ref":"agent/issue-101-555"}}\n' > "$DATA/pr-31.json"
checks sha7 success failure success
sweep
grep -Fxq 'pr close 7 --repo owner/repo --comment Superseded by #31, which fixed the failure tracked in #101.' "$GH_LOG" || fail "not superseded"
grep -Fq 'issue close 101 --repo owner/repo --reason completed --comment Closing: replacement pull request #31 merged.' "$GH_LOG" ||
  fail "issue left open after the replacement merged"
# Only a merged agent pull request of this issue supersedes it.
printf '{"number":31,"merged_at":"2026-12-18T10:00:00Z","head":{"ref":"agent/issue-1010-555"}}\n' > "$DATA/pr-31.json"
printf '[{"number":101,"title":"Bot pull request failing: #7","state":"open","labels":[{"name":"bot-pr-failure"}]}]\n' > "$DATA/issues.json"
sweep
[[ ! -s "$GH_LOG" || $(grep -Ec '^(pr close|issue close)' "$GH_LOG" || true) -eq 0 ]] || fail "superseded by another issue's pull request"

# Skipped: a pull request a person committed to, one failing under six hours, one still pending,
# Dependabot, a fork, a branch that is not a bot branch, and a red check that is not a gate.
reset
printf '[%s,%s,%s,%s,%s,%s,%s]\n' "$(pull 1 renovate/source/images/a 'renovate[bot]')" "$(pull 2 apko-lock/images-b)" \
  "$(pull 3 renovate-apk/imagesc-apk 'tektum[bot]')" "$(pull 4 renovate/x 'dependabot[bot]')" \
  "$(pull 5 local-package-revision/d | sed 's|"full_name":"owner/repo"|"full_name":"fork/repo"|')" \
  "$(pull 6 fix/e someone)" "$(pull 8 apko-lock/images-f)" > "$DATA/pulls.json"
for n in 1 2 3 4 5 6 8; do printf '[{"sha":"a",%s}]\n' "$bot" > "$DATA/commits-$n.json"; done
printf '[{"sha":"a",%s},{"sha":"b",%s}]\n' "$bot" "$person" > "$DATA/commits-1.json"
printf '[{"sha":"a",%s}]\n' "$spoofed" > "$DATA/commits-8.json"
checks sha1 failure success success
checks sha2 failure success success "$fresh"
checks sha3 failure pending success
for n in 4 5 6; do checks "sha$n" failure failure failure; done
checks sha8 failure success success
sweep
[[ $(grep -c '^issue create' "$GH_LOG" || true) -eq 0 && $(dispatches) -eq 0 ]] || fail "a skipped pull request was handed over"
grep -Fq 'skip #1: a person committed to it' "$work/out" || fail "human commit not reported"
grep -Fq 'skip #8: a person committed to it' "$work/out" || fail "spoofed bot commit accepted"
# A red check that is not a gate, and a bot branch a person opened, are not handed over either.
reset
printf '[%s,%s]\n' "$(pull 8 apko-lock/images-f)" "$(pull 9 renovate/g someone)" > "$DATA/pulls.json"
for n in 8 9; do printf '[{"sha":"a",%s}]\n' "$bot" > "$DATA/commits-$n.json"; done
checks sha8 success success success
jq '.check_runs += [{"id":3,"name":"CodeQL","status":"completed","conclusion":"failure","completed_at":"2026-12-18T05:00:00Z","html_url":"x"}]' \
  "$DATA/checks-sha8.json" > "$DATA/x.json" && mv "$DATA/x.json" "$DATA/checks-sha8.json"
checks sha9 failure success success
sweep
[[ $(grep -c '^issue create' "$GH_LOG" || true) -eq 0 && $(dispatches) -eq 0 ]] || fail "non-gate failure or person's pull request handed over"

# A cancelled or timed out gate keeps the pull request red, so it is handed over like a failure.
reset
printf '[%s,%s]\n' "$(pull 8 apko-lock/images-f)" "$(pull 9 apko-lock/images-g)" > "$DATA/pulls.json"
for n in 8 9; do printf '[{"sha":"a",%s}]\n' "$bot" > "$DATA/commits-$n.json"; done
checks sha8 success cancelled success
checks sha9 success success timed_out
sweep
[[ $(grep -c '^issue create' "$GH_LOG" || true) -eq 2 ]] || fail "cancelled or timed out gate not handed over"

# MAX_DISPATCH caps the runs of one sweep; a pull request past the budget gets no issue yet. Stale
# maintenance issues share the budget, after the bot pull requests.
reset
list=""
for n in 11 12 13; do
  list+="$(pull "$n" "apko-lock/images-$n"),"
  printf '[{"sha":"a",%s}]\n' "$bot" > "$DATA/commits-$n.json"
  checks "sha$n" failure success success
done
printf '[%s]\n' "${list%,}" > "$DATA/pulls.json"
printf '[{"number":40,"title":"Main build failing: x","state":"open","labels":[{"name":"main-failure"}]}]\n' > "$DATA/issues.json"
MAX_DISPATCH=2 sweep
for n in 11 12 13; do
  printf '{"state":"open","merged_at":null,"head":{"sha":"sha%s","ref":"apko-lock/images-%s"}}\n' "$n" "$n" > "$DATA/pr-$n.json"
done
printf '[]\n' | tee "$DATA/comments-101.json" > "$DATA/comments-102.json"
[[ $(dispatches) -eq 2 && $(grep -c '^issue create' "$GH_LOG") -eq 2 ]] || fail "MAX_DISPATCH not enforced"
grep -Fq 'issue=40' "$GH_LOG" && fail "stale issue went before bot pull requests"
MAX_DISPATCH=0 sweep
[[ $(dispatches) -eq 0 && $(grep -c '^issue create' "$GH_LOG" || true) -eq 0 ]] || fail "MAX_DISPATCH=0 dispatched"
# A failed dispatch is a warning; the sweep goes on.
reset
printf '[%s]\n' "$(pull 11 apko-lock/images-11)" > "$DATA/pulls.json"
printf '[{"sha":"a",%s}]\n' "$bot" > "$DATA/commits-11.json"
checks sha11 failure success success
printf '[{"number":40,"title":"Main build failing: x","state":"open","labels":[{"name":"main-failure"}]}]\n' > "$DATA/issues.json"
GH_FAIL_DISPATCH=101 sweep
grep -Fq 'could not dispatch the maintenance agent for #101' "$work/err" || fail "failed dispatch not warned"
grep -Fq 'issue=40' "$GH_LOG" || fail "sweep stopped after a failed dispatch"

# Stale maintenance issues: main-failure, and blocked-upstream once due, with no agent run in 24 hours
# and no open agent pull request.
reset
printf '[%s]\n' "$(pull 47 agent/issue-47-123 'tektum[bot]')" > "$DATA/pulls.json"
printf '[
  {"number":40,"title":"Main build failing: a","state":"open","labels":[{"name":"main-failure"}]},
  {"number":41,"title":"Main build failing: b","state":"open","labels":[{"name":"main-failure"}]},
  {"number":42,"title":"Main build failing: c","state":"open","labels":[{"name":"main-failure"},{"name":"needs-owner"}]},
  {"number":43,"title":"blocked","state":"open","labels":[{"name":"blocked-upstream"},{"name":"recheck-due"}]},
  {"number":44,"title":"blocked","state":"open","labels":[{"name":"blocked-upstream"}]},
  {"number":45,"title":"Main build failing: d","state":"closed","labels":[{"name":"main-failure"}]},
  {"number":46,"title":"Main build failing: e","state":"open","labels":[{"name":"main-failure"}]},
  {"number":47,"title":"Main build failing: f","state":"open","labels":[{"name":"main-failure"}]}]\n' > "$DATA/issues.json"
printf '{"workflow_runs":[
  {"display_title":"Maintenance agent: #41","conclusion":"success"},
  {"display_title":"Maintenance agent: #46","conclusion":"skipped"},
  {"display_title":"Maintenance agent: #4","conclusion":null},
  {"display_title":"Maintenance agent: route","conclusion":"success"}]}\n' > "$DATA/runs.json"
sweep
diff <(grep '^workflow run' "$GH_LOG") <(printf 'workflow run agent.yaml --repo owner/repo --ref main -f issue=%s\n' 40 43 46) ||
  fail "stale dispatch set"

# A failed gh read stops the sweep instead of reading as nothing to do.
reset
printf '[%s]\n' "$(pull 7 apko-lock/images-demo)" > "$DATA/pulls.json"
printf '[{"sha":"a",%s}]\n' "$bot" > "$DATA/commits-7.json"
if sweep 2>/dev/null; then fail "missing check runs read as nothing to do"; fi
[[ $(grep -c '^issue create' "$GH_LOG" || true) -eq 0 ]] || fail "opened an issue after a failed read"

printf 'passed scripts/test_bot_pr_failure_alerts.sh\n'
