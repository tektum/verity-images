#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"

cat > "$work/bin/gh" <<'EOF'
#!/bin/bash
set -euo pipefail
if [[ "$1 $2" == "issue list" ]]; then
  printf '%s\n' "$GH_ISSUES"
else
  printf '%s\n' "$*" >> "$GH_LOG"
  if [[ "$*" == "workflow run"*"issue=${GH_FAIL_DISPATCH:-none}" || "$*" == "issue edit ${GH_FAIL_LABEL:-none} "* ]]; then
    exit 1
  fi
fi
EOF
chmod +x "$work/bin/gh"

export GH_LOG="$work/gh.log"
export REPOSITORY=owner/repo
export TODAY=2026-12-10
: > "$GH_LOG"

# Due and overdue issues are labelled once; future, undated, and already labelled ones are not.
export GH_ISSUES='[
  {"number":1,"labels":[{"name":"blocked-upstream"}],"body":"<!-- recheck-after: 2026-12-10 -->"},
  {"number":2,"labels":[{"name":"blocked-upstream"}],"body":"notes\n<!-- recheck-after: 2026-12-01 -->\n"},
  {"number":3,"labels":[{"name":"blocked-upstream"}],"body":"<!-- recheck-after: 2026-12-11 -->"},
  {"number":4,"labels":[{"name":"blocked-upstream"}],"body":"no date"},
  {"number":5,"labels":[{"name":"blocked-upstream"},{"name":"recheck-due"}],"body":"<!-- recheck-after: 2026-12-01 -->"}
]'
PATH="$work/bin:$PATH" "$root/scripts/flag_blocked_rechecks.sh"
diff <(printf '%s\n' \
  'workflow run agent.yaml --repo owner/repo --ref main -f issue=1' \
  'issue edit 1 --repo owner/repo --add-label recheck-due' \
  'workflow run agent.yaml --repo owner/repo --ref main -f issue=2' \
  'issue edit 2 --repo owner/repo --add-label recheck-due') "$GH_LOG"

# A failed dispatch leaves the issue unlabelled, so the next daily run retries it.
: > "$GH_LOG"
GH_FAIL_DISPATCH=1 PATH="$work/bin:$PATH" "$root/scripts/flag_blocked_rechecks.sh"
diff <(printf '%s\n' \
  'workflow run agent.yaml --repo owner/repo --ref main -f issue=1' \
  'workflow run agent.yaml --repo owner/repo --ref main -f issue=2' \
  'issue edit 2 --repo owner/repo --add-label recheck-due') "$GH_LOG"

# A failed label write does not stop the remaining issues.
: > "$GH_LOG"
GH_FAIL_LABEL=1 PATH="$work/bin:$PATH" "$root/scripts/flag_blocked_rechecks.sh"
grep -Fxq 'issue edit 2 --repo owner/repo --add-label recheck-due' "$GH_LOG"

printf 'passed scripts/test_flag_blocked_rechecks.sh\n'
