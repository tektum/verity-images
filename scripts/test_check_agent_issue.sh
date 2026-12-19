#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"

# gh shim: the issue comes from GH_ISSUE, a permission from GH_PERMISSIONS ({login: permission}),
# both through the real --jq filter. A login missing from GH_PERMISSIONS is a failed read.
cat > "$work/bin/gh" <<'EOF'
#!/bin/bash
set -euo pipefail
case "$2" in
  repos/owner/repo/issues/7) jq -r "$4" <<<"$GH_ISSUE" ;;
  repos/owner/repo/collaborators/*/permission)
    login=${2#repos/owner/repo/collaborators/}; login=${login%/permission}
    jq -e --arg l "$login" '.[$l] | select(.) | {permission: .}' <<<"$GH_PERMISSIONS" | jq -r "$4" ;;
  *) printf 'unexpected gh %s\n' "$*" >&2; exit 1 ;;
esac
EOF
chmod +x "$work/bin/gh"
export REPOSITORY=owner/repo ISSUE=7 GH_PERMISSIONS='{"writer":"write","admin":"admin","reader":"read"}'

# issue AUTHOR [LABEL] [STATE]
issue() {
  jq -nc --arg a "$1" --arg l "${2:-main-failure}" --arg s "${3:-open}" \
    '{state: $s, user: {login: $a}, labels: [{name: $l}]}'
}
allowed() {
  PATH="$work/bin:$PATH" "$root/scripts/check_agent_issue.sh" 2> "$work/err" ||
    { printf 'refused: %s\n' "$1" >&2; cat "$work/err" >&2; exit 1; }
}
refused() {
  if PATH="$work/bin:$PATH" "$root/scripts/check_agent_issue.sh" 2> "$work/err"; then
    printf 'allowed: %s\n' "$1" >&2
    exit 1
  fi
}

GH_ISSUE=$(issue 'github-actions[bot]') allowed 'a main-failure issue the sweep opened'
GH_ISSUE=$(issue 'tektum[bot]' blocked-upstream) allowed 'a blocked-upstream issue the agent opened'
GH_ISSUE=$(issue writer bot-pr-failure) allowed 'an issue a writer opened'
GH_ISSUE=$(issue 'github-actions[bot]' campaign-task) allowed 'a campaign task the sweep opened'
GH_ISSUE=$(issue 'github-actions[bot]' code-scanning) allowed 'a code-scanning issue the sweep opened'
GH_ISSUE=$(issue admin) SENDER=writer allowed 'an issue event a writer made'
GH_ISSUE=$(issue writer bug) SENDER=admin allowed 'a request a writer opened, with no maintenance label'

# A dispatched run (no SENDER) still checks the issue's author: the sweep dispatches whoever wrote it.
GH_ISSUE=$(issue reader) refused 'a dispatch on an issue a reader opened'
GH_ISSUE=$(issue outsider) refused 'a dispatch on an issue an outsider opened'
GH_ISSUE=$(issue writer) SENDER=reader refused 'an issue event a reader made'
GH_ISSUE=$(issue 'github-actions[bot]') SENDER='github-actions[bot]' refused 'a bot sender'
GH_ISSUE=$(issue 'github-actions[bot]' bug) refused 'a bot issue that is not a maintenance issue'
GH_ISSUE=$(issue reader bug) SENDER=writer refused 'a request a reader opened, even when a writer comments'
GH_ISSUE=$(issue writer campaign) SENDER=writer refused 'a campaign issue, which the sweep works on'
GH_ISSUE=$(issue writer image-dashboard) SENDER=writer refused 'the image dashboard, which a person opened and the monitor rewrites'
GH_ISSUE=$(issue 'github-actions[bot]' main-failure closed) refused 'a closed issue'
GH_ISSUE=$(issue 'github-actions[bot]') ISSUE='7;x' refused 'an issue that is not a number'

printf 'passed scripts/test_check_agent_issue.sh\n'
