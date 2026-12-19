#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"

# The shim logs every call; GH_FAIL names a "<group> <command>" that must fail.
cat > "$work/bin/gh" <<'SHIM'
#!/bin/bash
set -euo pipefail
args="$*"
printf '%s\n' "${args//$'\n'/ }" >> "$GH_LOG"
[[ "$1 $2" != "${GH_FAIL:-}" ]] || exit 1
case "$1 $2" in
  "pr close") printf '%s\n' "$*" > "$GH_CLOSE" ;;
  "pr view") printf '%s\n' "${GH_PR_STATE:-OPEN}" ;;
  "issue view") printf '%s\n' "${GH_LABELLED:-false}" ;;
  "issue comment") cp "${@: -1}" "$GH_COMMENT" ;;
esac
SHIM
chmod +x "$work/bin/gh"

export GH_LOG="$work/gh.log" GH_COMMENT="$work/comment.md" GH_CLOSE="$work/close.txt"
export REPOSITORY=owner/repo ISSUE=42 PR_NUMBER=7
export FIRST_RUN_URL=https://github.com/owner/repo/actions/runs/111
export SECOND_RUN_URL=https://github.com/owner/repo/actions/runs/222

escalate() {
  : > "$GH_LOG"
  rm -f "$GH_COMMENT" "$GH_CLOSE"
  PATH="$work/bin:$PATH" "$root/scripts/escalate_agent_pr.sh" 2> "$work/stderr"
}

# The pull request is closed first, then the issue is labelled and commented, in that order.
escalate
diff <(grep -Eo '^(pr close 7 --repo owner/repo --comment|issue edit 42 --repo owner/repo --add-label needs-owner|issue comment 42 --repo owner/repo --body-file)' "$GH_LOG") <(
  printf '%s\n' 'pr close 7 --repo owner/repo --comment' \
    'issue edit 42 --repo owner/repo --add-label needs-owner' \
    'issue comment 42 --repo owner/repo --body-file')
[[ $(wc -l < "$GH_LOG") -eq 5 ]]
for text in "$GH_COMMENT" "$GH_CLOSE"; do
  grep -Fq "$FIRST_RUN_URL" "$text"
  grep -Fq "$SECOND_RUN_URL" "$text"
  grep -Fq '#7' "$text"
done

# A missing or malformed input is rejected before any gh call.
for name in REPOSITORY ISSUE PR_NUMBER FIRST_RUN_URL SECOND_RUN_URL; do
  if (unset "$name"; escalate); then
    printf 'accepted a missing %s\n' "$name" >&2
    exit 1
  fi
  [[ ! -s "$GH_LOG" ]]
done
for bad in ISSUE=0 ISSUE=4x PR_NUMBER=-1 PR_NUMBER=7\;x REPOSITORY=owner FIRST_RUN_URL=http://example.test/1 SECOND_RUN_URL=run-222; do
  if (export "${bad?}"; escalate); then
    printf 'accepted %s\n' "$bad" >&2
    exit 1
  fi
  [[ ! -s "$GH_LOG" ]]
done

# Labelled and no longer open: the handoff is finished, only the reads happen. A merged pull request
# needs no owner whether or not the label is there.
for case in "true CLOSED" "true MERGED" "false MERGED"; do
  GH_LABELLED=${case% *} GH_PR_STATE=${case#* } escalate
  [[ $(wc -l < "$GH_LOG") -le 2 ]]
  [[ $(grep -Ec '^(pr close|issue edit|issue comment)' "$GH_LOG") -eq 0 ]]
done
# Labelled but still open (the close failed): close it and say why.
GH_LABELLED=true escalate
grep -Fq 'pr close 7 --repo owner/repo --comment' "$GH_LOG"
grep -Fq "$SECOND_RUN_URL" "$GH_COMMENT"
# Closed without the label (a handoff cut short): not closed again, the issue is flagged.
GH_PR_STATE=CLOSED escalate
[[ $(grep -c '^pr close' "$GH_LOG") -eq 0 ]]
grep -Fq 'issue edit 42 --repo owner/repo --add-label needs-owner' "$GH_LOG"
grep -Fq "$SECOND_RUN_URL" "$GH_COMMENT"
if GH_FAIL='pr view' escalate; then
  printf 'continued after a failed pr view\n' >&2
  exit 1
fi

# A pull request that cannot be closed stops the script: no label, no comment.
if GH_FAIL='pr close' escalate; then
  printf 'continued after a failed pr close\n' >&2
  exit 1
fi
[[ $(wc -l < "$GH_LOG") -eq 3 ]]
[[ ! -e "$GH_COMMENT" ]]

# Another cause (reviews the agent could not settle) needs no failing runs: it says why, with one link.
(unset FIRST_RUN_URL; REASON='Reviewers still have unresolved threads after 3 agent revisions' escalate)
grep -Fq 'pr close 7 --repo owner/repo --comment' "$GH_LOG"
grep -Fq 'Reviewers still have unresolved threads after 3 agent revisions, so pull request #7 is closed' "$GH_COMMENT"
grep -Fxq -e "- Run: ${SECOND_RUN_URL}" "$GH_COMMENT"
if grep -Fq 'build in two attempts' "$GH_COMMENT"; then printf 'the review handoff blamed the build\n' >&2; exit 1; fi
if (export REASON=$'two\nlines'; escalate); then printf 'accepted a multi-line reason\n' >&2; exit 1; fi

printf 'passed scripts/test_escalate_agent_pr.sh\n'
