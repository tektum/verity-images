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

# An issue that already carries needs-owner was handed over: only the read happens.
GH_LABELLED=true escalate
diff <(printf '%s\n' 'issue view 42 --repo owner/repo --json labels --jq [.labels[].name] | index("needs-owner") != null') "$GH_LOG"
# A pull request that is already closed (a handoff cut short) is not closed again, but the issue is flagged.
for state in CLOSED MERGED; do
  GH_PR_STATE=$state escalate
  [[ $(grep -c '^pr close' "$GH_LOG") -eq 0 ]]
  grep -Fq 'issue edit 42 --repo owner/repo --add-label needs-owner' "$GH_LOG"
  grep -Fq "$SECOND_RUN_URL" "$GH_COMMENT"
done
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

printf 'passed scripts/test_escalate_agent_pr.sh\n'
