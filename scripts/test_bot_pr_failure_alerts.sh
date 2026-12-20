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
  "api --method")
    printf '%s\n' "$*" >> "$GH_LOG" ;;
  "api "*)
    case "$url" in
      repos/owner/repo/issues\?*)
        labels=${url#*labels=}; labels=${labels%%&*}
        jq --arg labels "$labels" '[.[] | select(.state == "open" and
          ([.labels[].name] | contains($labels | split(","))))]' "$DATA/issues.json" > "$DATA/view.json"
        read_json view.json ;;
      repos/owner/repo/issues/*/comments*)
        n=${url#repos/owner/repo/issues/}; n="comments-${n%%/*}.json"
        [[ -f "$DATA/$n" ]] || printf '[]\n' > "$DATA/$n"
        read_json "$n" ;;
      repos/owner/repo/issues/*)
        jq --argjson n "${url##*/}" '.[] | select(.number == $n)' "$DATA/issues.json" > "$DATA/view.json"
        read_json view.json ;;
      repos/owner/repo/pulls\?*) read_json pulls.json ;;
      repos/owner/repo/pulls/*/commits*) n=${url#repos/owner/repo/pulls/}; read_json "commits-${n%%/*}.json" ;;
      repos/owner/repo/pulls/*) read_json "pr-${url##*/}.json" ;;
      repos/owner/repo/commits/*/check-runs*) s=${url#repos/owner/repo/commits/}; read_json "checks-${s%%/*}.json" ;;
      repos/owner/repo/collaborators/*/permission) n=${url#repos/owner/repo/collaborators/}; read_json "perm-${n%%/*}.json" ;;
      repos/owner/repo/actions/workflows/agent.yaml/runs*) read_json runs.json ;;
      *) printf 'unexpected gh %s\n' "$*" >&2; exit 1 ;;
    esac ;;
  "issue create")
    printf '%s\n' "$*" >> "$GH_LOG"
    for i in "${!args[@]}"; do
      [[ "${args[i]}" != --title ]] || title=${args[i + 1]}
      [[ "${args[i]}" != --label ]] || label=${args[i + 1]}
      [[ "${args[i]}" != --body-file ]] || cp "${args[i + 1]}" "$DATA/body.md"
    done
    number=$(jq '[.[].number, 100] | max + 1' "$DATA/issues.json")
    jq --argjson n "$number" --arg t "$title" --arg l "$label" --rawfile b "$DATA/body.md" \
      '. + [{number: $n, title: $t, body: $b, state: "open", user: {login: "github-actions[bot]"},
        labels: [{name: $l}]}]' \
      "$DATA/issues.json" > "$DATA/next.json"
    mv "$DATA/next.json" "$DATA/issues.json"
    printf 'https://github.com/owner/repo/issues/%s\n' "$number" ;;
  "issue edit")
    printf '%s\n' "$*" >> "$GH_LOG"
    for i in "${!args[@]}"; do
      [[ "${args[i]}" == --body-file ]] || continue
      cp "${args[i + 1]}" "$DATA/body.md"
      jq --argjson n "$3" --rawfile b "$DATA/body.md" 'map(if .number == $n then .body = $b else . end)' \
        "$DATA/issues.json" > "$DATA/next.json"
      mv "$DATA/next.json" "$DATA/issues.json"
    done ;;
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

# pull NUMBER BRANCH [AUTHOR] [AUTO-MERGE] [CREATED]: one open pull request from this repository,
# by default eligible (a bot enabled auto-merge) and opened long ago.
eligible='{"enabled_by":{"login":"tektum[bot]"}}'
pull() {
  local user=${3:-github-actions[bot]} type=User
  [[ "$user" != *"[bot]" ]] || type=Bot
  printf '{"number":%s,"draft":false,"user":{"login":"%s","type":"%s"},"head":{"ref":"%s","sha":"sha%s","repo":{"full_name":"owner/repo"}},"auto_merge":%s,"created_at":"%s"}' \
    "$1" "$user" "$type" "$2" "$1" "${4:-$eligible}" "${5:-2026-12-01T00:00:00Z}"
}
# tracking NUMBER PR [LABELS]: an open bot-pr-failure issue the sweep opened, pinned to sha<PR>.
tracking() {
  printf '{"number":%s,"title":"Bot pull request failing: #%s","body":"- Head: sha%s\\n","state":"open","user":{"login":"github-actions[bot]"},"labels":[{"name":"bot-pr-failure"}%s]}' \
    "$1" "$2" "$2" "${3:-}"
}
# issue NUMBER LABEL... : an open maintenance issue the main-failure sweep opened.
issue() {
  local n=$1 labels
  shift
  labels=$(printf '{"name":"%s"},' "$@")
  printf '{"number":%s,"title":"Main build failing: x%s","state":"open","user":{"login":"github-actions[bot]"},"labels":[%s]}' \
    "$n" "$n" "${labels%,}"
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
printf '{"state":"open","merged_at":null,"head":{"sha":"sha7","ref":"apko-lock/images-demo"},"auto_merge":%s}\n' "$eligible" > "$DATA/pr-7.json"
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
jq 'map(.labels -= [{name: "needs-owner"}])' "$DATA/issues.json" > "$DATA/x.json" && mv "$DATA/x.json" "$DATA/issues.json"
# One whose bot pull request lost its auto-merge goes to an owner instead.
printf '{"state":"open","merged_at":null,"head":{"sha":"sha7","ref":"apko-lock/images-demo"},"auto_merge":null}\n' > "$DATA/pr-7.json"
sweep
[[ $(dispatches) -eq 0 ]] || fail "ineligible bot pull request dispatched again"
grep -Fxq 'issue edit 101 --repo owner/repo --add-label needs-owner' "$GH_LOG" || fail "ineligible bot pull request not handed to an owner"
printf '{"state":"open","merged_at":null,"head":{"sha":"sha7","ref":"apko-lock/images-demo"},"auto_merge":%s}\n' "$eligible" > "$DATA/pr-7.json"

# A green head closes the issue.
checks sha7 success success success
sweep
grep -Fq 'issue close 101 --repo owner/repo --reason completed --comment Closing: pull request #7 passes its required checks.' "$GH_LOG" ||
  fail "green did not close"
[[ $(dispatches) -eq 0 ]] || fail "dispatched after green"

# The lock refresh force-pushes the branch daily: a new head that still fails keeps the same issue,
# which is repinned to it, and an answered issue is not dispatched again for the move.
printf '[%s]\n' "$(tracking 101 7)" > "$DATA/issues.json"
printf '{"state":"open","merged_at":null,"head":{"sha":"sha8","ref":"apko-lock/images-demo"},"auto_merge":%s}\n' "$eligible" > "$DATA/pr-7.json"
printf '[{"sha":"b",%s}]\n' "$bot" > "$DATA/commits-7.json"
printf '[{"user":{"login":"tektum[bot]"},"body":"Blocked upstream: #9"}]\n' > "$DATA/comments-101.json"
checks sha8 success failure success
sweep
[[ $(grep -Ec '^issue (close|create)' "$GH_LOG" || true) -eq 0 && $(dispatches) -eq 0 ]] || fail "moved head replaced the issue"
grep -Eq '^issue edit 101 --repo owner/repo --body-file ' "$GH_LOG" || fail "moved head not repinned"
grep -Fxq -- '- Head: sha8' "$DATA/body.md" || fail "repinned to the wrong head"
# Repinned, the next sweep sees nothing to do.
sweep
[[ $(grep -Ec '^issue (close|create|edit)' "$GH_LOG" || true) -eq 0 ]] || fail "a repinned issue changed again"
# An unanswered issue is dispatched again on its new pin.
printf '[%s]\n' "$(tracking 101 7)" > "$DATA/issues.json"
printf '[]\n' > "$DATA/comments-101.json"
sweep
grep -Fxq 'workflow run agent.yaml --repo owner/repo --ref main -f issue=101' "$GH_LOG" || fail "unanswered repinned issue not dispatched"
# Under a running agent, which works on the old pin, the pin waits for the next sweep.
printf '[%s]\n' "$(tracking 101 7)" > "$DATA/issues.json"
printf '{"workflow_runs":[{"display_title":"Maintenance agent: #101","conclusion":null}]}\n' > "$DATA/runs.json"
sweep
[[ $(grep -Ec '^(issue|workflow)' "$GH_LOG" || true) -eq 0 ]] || fail "repinned under a running agent"
printf '{"workflow_runs":[]}\n' > "$DATA/runs.json"
# A person's commit on the new head, or a green new head, closes the issue.
printf '[{"sha":"b",%s}]\n' "$person" > "$DATA/commits-7.json"
sweep
grep -Fq 'issue close 101 --repo owner/repo --reason completed --comment Closing: a person committed to pull request #7' "$GH_LOG" ||
  fail "a person's commit on the moved head kept the issue"
printf '[%s]\n' "$(tracking 101 7)" > "$DATA/issues.json"
checks sha8 success success success
sweep
grep -Fq 'Closing: pull request #7 passes its required checks.' "$GH_LOG" || fail "green new head kept the issue"

# Only an issue the sweep opened is tracked: a person's issue with the same title is ignored.
reset
printf '[%s]\n' "$(tracking 101 7 | sed 's/github-actions\[bot\]/someone/')" > "$DATA/issues.json"
printf '{"state":"closed","merged_at":null,"head":{"sha":"sha7","ref":"apko-lock/images-demo"}}\n' > "$DATA/pr-7.json"
sweep
[[ $(grep -c '^issue close' "$GH_LOG" || true) -eq 0 ]] || fail "acted on a person's issue"

# A merged or closed pull request closes its issue.
for state in '"closed","merged_at":"2026-12-18T10:00:00Z"' '"closed","merged_at":null'; do
  reset
  printf '[%s]\n' "$(tracking 101 7)" > "$DATA/issues.json"
  printf '{"state":%s,"head":{"sha":"sha7","ref":"apko-lock/images-demo"}}\n' "$state" > "$DATA/pr-7.json"
  printf '[]\n' > "$DATA/comments-101.json"
  sweep
  grep -Eq '^issue close 101 .*pull request #7 (merged|was closed)' "$GH_LOG" || fail "closed pull request kept the issue open"
  [[ $(grep -c '^pr close' "$GH_LOG" || true) -eq 0 ]] || fail "closed a closed pull request"
done

# A merged replacement from the agent that says `Supersedes #7` closes the leftover bot pull request
# as superseded, then the issue.
reset
printf '[%s]\n' "$(tracking 101 7 ',{"name":"needs-owner"}')" > "$DATA/issues.json"
printf '{"state":"open","merged_at":null,"head":{"sha":"sha7","ref":"renovate/source/images/demo"}}\n' > "$DATA/pr-7.json"
printf '[{"user":{"login":"someone"},"body":"Pull request: https://github.com/owner/repo/pull/30"},
  {"user":{"login":"tektum[bot]"},"body":"Fixed.\\n\\nPull request: https://github.com/owner/repo/pull/31\\n"}]\n' > "$DATA/comments-101.json"
printf '{"number":31,"merged_at":"2026-12-18T10:00:00Z","head":{"ref":"agent/issue-101-555"},"body":"Fix.\\n\\nSupersedes #7\\n"}\n' > "$DATA/pr-31.json"
checks sha7 success failure success
sweep
grep -Fxq 'pr close 7 --repo owner/repo --comment Superseded by #31, which fixed the failure tracked in #101.' "$GH_LOG" || fail "not superseded"
grep -Fq 'issue close 101 --repo owner/repo --reason completed --comment Closing: replacement pull request #31 merged.' "$GH_LOG" ||
  fail "issue left open after the replacement merged"
# A merged fix on main, without `Supersedes #7` (or superseding another number), leaves the bot pull
# request open and asks Renovate to rebase it.
for body in '"Fix on main."' '"Supersedes #70"' null; do
  printf '{"number":31,"merged_at":"2026-12-18T10:00:00Z","head":{"ref":"agent/issue-101-555"},"body":%s}\n' "$body" > "$DATA/pr-31.json"
  printf '[%s]\n' "$(tracking 101 7)" > "$DATA/issues.json"
  sweep
  [[ $(grep -c '^pr close' "$GH_LOG" || true) -eq 0 ]] || fail "a fix on main closed the bot pull request"
  grep -Fxq 'api --method POST repos/owner/repo/issues/7/labels -f labels[]=rebase' "$GH_LOG" || fail "no rebase asked"
  grep -Fq 'issue close 101 --repo owner/repo --reason completed --comment Closing: fix #31 merged on main' "$GH_LOG" ||
    fail "issue left open after a fix on main"
done
# Only a merged agent pull request of this issue counts.
printf '{"number":31,"merged_at":"2026-12-18T10:00:00Z","head":{"ref":"agent/issue-1010-555"},"body":"Supersedes #7"}\n' > "$DATA/pr-31.json"
printf '[%s]\n' "$(tracking 101 7)" > "$DATA/issues.json"
sweep
[[ $(grep -Ec '^(pr close|issue close|api --method)' "$GH_LOG" || true) -eq 0 ]] || fail "superseded by another issue's pull request"

# Skipped: a pull request a person committed to, one opened under six hours ago, one still pending,
# Dependabot, a fork, a branch that is not a bot branch, a red check that is not a gate, and one
# that policy leaves to a person (no bot enabled auto-merge: a major, literal-stream or disabled-image bump).
reset
printf '[%s,%s,%s,%s,%s,%s,%s,%s]\n' "$(pull 1 renovate/source/images/a 'renovate[bot]')" \
  "$(pull 2 apko-lock/images-b github-actions[bot] "$eligible" "$fresh")" \
  "$(pull 3 renovate-apk/imagesc-apk 'tektum[bot]')" "$(pull 4 renovate/x 'dependabot[bot]')" \
  "$(pull 5 local-package-revision/d | sed 's|"full_name":"owner/repo"|"full_name":"fork/repo"|')" \
  "$(pull 6 fix/e someone)" "$(pull 8 apko-lock/images-f)" \
  "$(pull 10 renovate/source/images/major 'renovate[bot]' null)" > "$DATA/pulls.json"
for n in 1 2 3 4 5 6 8 10; do printf '[{"sha":"a",%s}]\n' "$bot" > "$DATA/commits-$n.json"; done
printf '[{"sha":"a",%s},{"sha":"b",%s}]\n' "$bot" "$person" > "$DATA/commits-1.json"
printf '[{"sha":"a",%s}]\n' "$spoofed" > "$DATA/commits-8.json"
checks sha1 failure success success
checks sha2 failure success success
checks sha3 failure pending success
for n in 4 5 6 10; do checks "sha$n" failure failure failure; done
checks sha8 failure success success
sweep
[[ $(grep -c '^issue create' "$GH_LOG" || true) -eq 0 && $(dispatches) -eq 0 ]] || fail "a skipped pull request was handed over"
grep -Fq 'skip #1: a person committed to it' "$work/out" || fail "human commit not reported"
grep -Fq 'skip #2: opened under 6 hours ago' "$work/out" || fail "young pull request not reported"
grep -Fq 'skip #8: a person committed to it' "$work/out" || fail "spoofed bot commit accepted"
grep -Fq 'skip #10: no bot enabled auto-merge, so a person reviews it' "$work/out" || fail "major bump handed to the agent"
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

# The age is the pull request's: a daily re-push makes every failure fresh, and it still goes over.
reset
printf '[%s]\n' "$(pull 8 apko-lock/images-f)" > "$DATA/pulls.json"
printf '[{"sha":"a",%s}]\n' "$bot" > "$DATA/commits-8.json"
checks sha8 failure success success 2026-12-18T11:59:00Z
sweep
[[ $(grep -c '^issue create' "$GH_LOG" || true) -eq 1 ]] || fail "re-pushed red pull request not handed over"

# A gate that never reported is a failure once every other check finished an hour ago.
reset
printf '[%s]\n' "$(pull 8 apko-lock/images-f)" > "$DATA/pulls.json"
printf '[{"sha":"a",%s}]\n' "$bot" > "$DATA/commits-8.json"
checks sha8 success success success
jq '.check_runs |= map(select(.name != "build-gate"))' "$DATA/checks-sha8.json" > "$DATA/x.json"
cp "$DATA/x.json" "$DATA/checks-sha8.json"
sweep
[[ $(grep -c '^issue create' "$GH_LOG" || true) -eq 1 ]] || fail "missing gate not handed over"
grep -Fxq '  - build-gate never reported on this head' "$DATA/body.md" || fail "missing gate not named"
reset
printf '[%s]\n' "$(pull 8 apko-lock/images-f)" > "$DATA/pulls.json"
printf '[{"sha":"a",%s}]\n' "$bot" > "$DATA/commits-8.json"
checks sha8 success success success 2026-12-18T11:30:00Z
jq '.check_runs |= map(select(.name != "build-gate"))' "$DATA/checks-sha8.json" > "$DATA/x.json"
cp "$DATA/x.json" "$DATA/checks-sha8.json"
sweep
[[ $(grep -c '^issue create' "$GH_LOG" || true) -eq 0 ]] || fail "a gate that may still start was called missing"

# MAX_DISPATCH caps the new issues of one sweep; a pull request past the budget gets no issue yet.
# Stale maintenance issues have a budget of their own, so new red pull requests cannot starve them.
reset
list=""
for n in 11 12 13; do
  list+="$(pull "$n" "apko-lock/images-$n"),"
  printf '[{"sha":"a",%s}]\n' "$bot" > "$DATA/commits-$n.json"
  checks "sha$n" failure success success
done
printf '[%s]\n' "${list%,}" > "$DATA/pulls.json"
printf '[%s]\n' "$(issue 40 main-failure)" > "$DATA/issues.json"
MAX_DISPATCH=2 sweep
for n in 11 12 13; do
  printf '{"state":"open","merged_at":null,"head":{"sha":"sha%s","ref":"apko-lock/images-%s"}}\n' "$n" "$n" > "$DATA/pr-$n.json"
done
printf '[]\n' | tee "$DATA/comments-101.json" > "$DATA/comments-102.json"
[[ $(dispatches) -eq 3 && $(grep -c '^issue create' "$GH_LOG") -eq 2 ]] || fail "MAX_DISPATCH not enforced"
grep -Fq 'issue=40' "$GH_LOG" || fail "a stale issue was starved by new bot pull requests"
MAX_DISPATCH=0 sweep
[[ $(dispatches) -eq 0 && $(grep -c '^issue create' "$GH_LOG" || true) -eq 0 ]] || fail "MAX_DISPATCH=0 dispatched"
# Under the budget the oldest red pull requests go first, whatever order GitHub lists them in
# (newest first), so an old one is not starved by newer ones every sweep.
reset
printf '[%s,%s,%s]\n' "$(pull 13 apko-lock/images-13 github-actions[bot] "$eligible" 2026-12-10T00:00:00Z)" \
  "$(pull 12 apko-lock/images-12 github-actions[bot] "$eligible" 2026-12-05T00:00:00Z)" \
  "$(pull 11 apko-lock/images-11 github-actions[bot] "$eligible" 2026-12-07T00:00:00Z)" > "$DATA/pulls.json"
for n in 11 12 13; do
  printf '[{"sha":"a",%s}]\n' "$bot" > "$DATA/commits-$n.json"
  checks "sha$n" failure success success
done
MAX_DISPATCH=2 sweep
diff <(grep '^issue create' "$GH_LOG" | sed 's/.*failing: \(#[0-9]*\) .*/\1/') <(printf '#12\n#11\n') || fail "not oldest first"
# A failed dispatch is a warning; the sweep goes on.
reset
printf '[%s]\n' "$(pull 11 apko-lock/images-11)" > "$DATA/pulls.json"
printf '[{"sha":"a",%s}]\n' "$bot" > "$DATA/commits-11.json"
checks sha11 failure success success
printf '[%s]\n' "$(issue 40 main-failure)" > "$DATA/issues.json"
GH_FAIL_DISPATCH=101 sweep
grep -Fq 'could not dispatch the maintenance agent for #101' "$work/err" || fail "failed dispatch not warned"
grep -Fq 'issue=40' "$GH_LOG" || fail "sweep stopped after a failed dispatch"

# Stale maintenance issues: main-failure, and blocked-upstream once due, that a bot opened, with no
# agent run in 24 hours. An agent pull request open for a day sends its issue to an owner.
reset
printf '[%s,%s]\n' "$(pull 47 agent/issue-47-123 'tektum[bot]')" \
  "$(pull 48 agent/issue-48-123 'tektum[bot]' null 2026-12-18T00:00:00Z)" > "$DATA/pulls.json"
printf '[%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s]\n' "$(issue 40 main-failure)" "$(issue 41 main-failure)" \
  "$(issue 42 main-failure needs-owner)" "$(issue 43 blocked-upstream recheck-due)" "$(issue 44 blocked-upstream)" \
  "$(issue 45 main-failure | sed 's/"open"/"closed"/')" "$(issue 46 main-failure)" "$(issue 47 main-failure)" \
  "$(issue 48 main-failure)" "$(issue 49 main-failure | sed 's/github-actions\[bot\]/someone/')" \
  "$(issue 50 code-scanning)" "$(issue 51 code-scanning | sed 's/github-actions\[bot\]/someone/')" > "$DATA/issues.json"
printf '{"workflow_runs":[
  {"display_title":"Maintenance agent: #41","conclusion":"success"},
  {"display_title":"Maintenance agent: #46","conclusion":"skipped"},
  {"display_title":"Maintenance agent: #4","conclusion":null},
  {"display_title":"Maintenance agent: route","conclusion":"success"}]}\n' > "$DATA/runs.json"
sweep
diff <(grep '^workflow run' "$GH_LOG") <(printf 'workflow run agent.yaml --repo owner/repo --ref main -f issue=%s\n' 40 43 46 50) ||
  fail "stale dispatch set"
diff <(grep '^issue edit' "$GH_LOG") <(printf 'issue edit 47 --repo owner/repo --add-label needs-owner\n') ||
  fail "a day-old agent pull request not handed to an owner"
OWNER=boss sweep
grep -Fxq 'issue edit 47 --repo owner/repo --add-label needs-owner --add-assignee boss' "$GH_LOG" || fail "owner not assigned"

# An issue whose latest answer points to an open blocked-upstream issue waits until that one is due.
reset
printf '[%s,%s]\n' "$(issue 40 main-failure)" "$(issue 60 blocked-upstream)" > "$DATA/issues.json"
printf '[{"user":{"login":"tektum[bot]"},"body":"Waits.\\n\\nBlocked upstream: https://github.com/owner/repo/issues/60\\n"}]\n' > "$DATA/comments-40.json"
sweep
[[ $(dispatches) -eq 0 ]] || fail "dispatched an issue blocked upstream"
grep -Fq 'skip #40: blocked upstream by #60 until it is due' "$work/out" || fail "blocked skip not reported"
jq 'map(if .number == 60 then .labels += [{name: "recheck-due"}] else . end)' "$DATA/issues.json" > "$DATA/x.json"
cp "$DATA/x.json" "$DATA/issues.json"
sweep
grep -Fq 'issue=40' "$GH_LOG" || fail "a due blocker did not release its issue"

# Three agent answers without a merged fix send the issue to an owner; a merged fix keeps it going.
reset
printf '[%s]\n' "$(issue 40 main-failure)" > "$DATA/issues.json"
printf '[{"user":{"login":"tektum[bot]"},"body":"Pull request: https://github.com/owner/repo/pull/31"},
  {"user":{"login":"tektum[bot]"},"body":"Rebuilding from main"},
  {"user":{"login":"github-actions[bot]"},"body":"The maintenance agent run failed"},
  {"user":{"login":"tektum[bot]"},"body":"Needs a shared change."}]\n' > "$DATA/comments-40.json"
# Only a merged agent pull request of this issue counts as its fix.
for pr31 in '"merged_at":null,"head":{"ref":"agent/issue-40-1"}' '"merged_at":"2026-12-17T00:00:00Z","head":{"ref":"renovate/other"}'; do
  printf '[%s]\n' "$(issue 40 main-failure)" > "$DATA/issues.json"
  printf '{"number":31,%s}\n' "$pr31" > "$DATA/pr-31.json"
  sweep
  [[ $(dispatches) -eq 0 ]] || fail "dispatched after three answers"
  grep -Fxq 'issue edit 40 --repo owner/repo --add-label needs-owner' "$GH_LOG" || fail "three answers not handed to an owner"
done
printf '[%s]\n' "$(issue 40 main-failure)" > "$DATA/issues.json"
printf '{"number":31,"merged_at":"2026-12-17T00:00:00Z","head":{"ref":"agent/issue-40-1"}}\n' > "$DATA/pr-31.json"
sweep
grep -Fq 'issue=40' "$GH_LOG" || fail "an issue with a merged fix was not dispatched"

# A maintainer's pull request whose gates failed a day ago, with nothing pending, gets one pr-failure
# issue and one run. Skipped: one red for under a day, a draft, one whose author has no write access.
reset
printf '[%s,%s,%s,%s]\n' "$(pull 20 fix/a maint)" "$(pull 21 fix/b maint)" \
  "$(pull 22 fix/c maint | sed 's/"draft":false/"draft":true/')" "$(pull 23 fix/d visitor)" > "$DATA/pulls.json"
printf '{"permission":"write"}\n' > "$DATA/perm-maint.json"
printf '{"permission":"read"}\n' > "$DATA/perm-visitor.json"
for n in 20 22 23; do checks "sha$n" success failure success 2026-12-17T11:00:00Z; done
checks sha21 success failure success
sweep
grep -Fq 'issue create --repo owner/repo --label pr-failure --title Pull request failing: #20 ' "$GH_LOG" &&
  [[ $(grep -c '^issue create' "$GH_LOG") -eq 1 ]] || fail "red maintainer pull request not handed over, or a skipped one was"
[[ $(dispatches) -eq 1 ]] || fail "maintainer pull request not dispatched once"
grep -Fxq -- '- Head: sha20' "$DATA/body.md" || fail "maintainer pull request head not pinned"
grep -Fq 'skip #21: red for under 24 hours' "$work/out" || fail "a fresh red maintainer pull request was not left to its author"
grep -Fq 'skip #23: visitor has no write access' "$work/out" || fail "a non-writer's pull request was not skipped"
# Its issue stays while the pull request is red, follows a new red head, and closes once it is green,
# merged or closed. The person's pull request itself is never closed or labelled, even when an
# agent pull request says it supersedes it.
printf '[%s]\n' "$(pull 20 fix/a maint)" > "$DATA/pulls.json"
printf '{"state":"open","merged_at":null,"head":{"sha":"sha20","ref":"fix/a"},"auto_merge":null}\n' > "$DATA/pr-20.json"
printf '[{"user":{"login":"tektum[bot]"},"body":"Pull request: https://github.com/owner/repo/pull/31"}]\n' > "$DATA/comments-101.json"
printf '{"number":31,"merged_at":"2026-12-18T10:00:00Z","head":{"ref":"agent/issue-101-555"},"body":"Supersedes #20"}\n' > "$DATA/pr-31.json"
sweep
[[ $(grep -Ec '^(issue|pr close|api --method|workflow)' "$GH_LOG" || true) -eq 0 ]] || fail "a red maintainer pull request's issue changed"
printf '{"state":"open","merged_at":null,"head":{"sha":"sha21","ref":"fix/a"},"auto_merge":null}\n' > "$DATA/pr-20.json"
# A new head the person pushed is left to them for a day, then repinned.
sweep
[[ $(grep -Ec '^(issue|workflow)' "$GH_LOG" || true) -eq 0 ]] || fail "a fresh red head of a person's pull request was repinned or dispatched"
checks sha21 success failure success 2026-12-17T11:00:00Z
sweep
grep -Eq '^issue edit 101 --repo owner/repo --body-file ' "$GH_LOG" || fail "maintainer pull request not repinned"
checks sha21 success success success
sweep
grep -Fq 'issue close 101 --repo owner/repo --reason completed --comment Closing: pull request #20 passes its required checks.' "$GH_LOG" ||
  fail "green maintainer pull request kept its issue"
for state in '"closed","merged_at":"2026-12-18T10:00:00Z"' '"closed","merged_at":null'; do
  jq 'map(.state = "open")' "$DATA/issues.json" > "$DATA/x.json" && mv "$DATA/x.json" "$DATA/issues.json"
  printf '{"state":%s,"head":{"sha":"sha21","ref":"fix/a"}}\n' "$state" > "$DATA/pr-20.json"
  sweep
  grep -Eq '^issue close 101 .*pull request #20 (merged|was closed)' "$GH_LOG" || fail "closed maintainer pull request kept the issue"
done
grep -Eq '^(pr |api --method)' "$GH_LOG" && fail "acted on a person's pull request"
# Never answered, it is dispatched again after a day like a bot-pr-failure issue.
jq 'map(.state = "open")' "$DATA/issues.json" > "$DATA/x.json" && mv "$DATA/x.json" "$DATA/issues.json"
printf '{"state":"open","merged_at":null,"head":{"sha":"sha21","ref":"fix/a"}}\n' > "$DATA/pr-20.json"
checks sha21 success failure success 2026-12-17T11:00:00Z
jq 'map(.body = "- Head: sha21\n")' "$DATA/issues.json" > "$DATA/x.json" && mv "$DATA/x.json" "$DATA/issues.json"
printf '[]\n' > "$DATA/comments-101.json"
sweep
diff <(grep '^workflow run' "$GH_LOG") <(printf 'workflow run agent.yaml --repo owner/repo --ref main -f issue=101\n') ||
  fail "unanswered pr-failure issue not dispatched again"

# A failed gh read stops the sweep instead of reading as nothing to do.
reset
printf '[%s]\n' "$(pull 7 apko-lock/images-demo)" > "$DATA/pulls.json"
printf '[{"sha":"a",%s}]\n' "$bot" > "$DATA/commits-7.json"
if sweep 2>/dev/null; then fail "missing check runs read as nothing to do"; fi
[[ $(grep -c '^issue create' "$GH_LOG" || true) -eq 0 ]] || fail "opened an issue after a failed read"

printf 'passed scripts/test_bot_pr_failure_alerts.sh\n'
