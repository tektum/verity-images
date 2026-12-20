#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export REPOSITORY=owner/repo EXPECTED_HEAD_SHA=abc123

# write <branch> <files json> [jq edit of the pull request] [jq edit of the commits] [jq edit of the Lint runs]
write() {
  jq -n --arg ref "$1" --argjson files "$2" '{
    state: "open", draft: false, commits: 1, additions: 3, deletions: 1,
    changed_files: ($files | length),
    user: {login: "tektum[bot]", type: "Bot"},
    base: {ref: "main"},
    head: {ref: $ref, sha: "abc123", repo: {full_name: "owner/repo"}}
  } | '"${3:-.}" > "$work/pull.json"
  jq -n '[{sha: "abc123", parents: [{}], author: {login: "tektum[bot]"},
    commit: {author: {email: "1+tektum[bot]@users.noreply.github.com"}}}] | '"${4:-.}" > "$work/commits.json"
  jq '[.[] | if type == "string" then {filename: ., additions: 1, deletions: 1} else . end]' <<<"$2" > "$work/files.json"
  # Lint runs started by the bot for every commit, so earlier commits are proven pushes.
  jq '[.[] | {head_sha: .sha, event: "pull_request", actor: {login: "tektum[bot]"},
    triggering_actor: {login: "tektum[bot]"}}] | '"${5:-.}" "$work/commits.json" > "$work/runs.json"
}

validate() {
  "$root/scripts/validate_bot_pr.sh" "$work/pull.json" "$work/commits.json" "$work/files.json" "$work/runs.json"
}

approved() {
  [[ "$(validate)" == abc123 ]] || { printf 'expected approval: %s\n' "$1" >&2; exit 1; }
}

refused() {
  if validate > /dev/null 2> "$work/stderr"; then
    printf 'expected refusal: %s\n' "$1" >&2
    exit 1
  fi
  grep -Fq "$2" "$work/stderr" || { printf 'wrong reason for: %s\n' "$1" >&2; cat "$work/stderr" >&2; exit 1; }
}

apk='["images/buf/apko.yaml","images/buf/apko.lock.json","images/openjdk/25/jre.apko.lock.json"]'
agent='["images/crane/melange.yaml","images/crane/pipelines/fetch.yaml"]'

write renovate-apk/imagesbuf-apk "$apk"
approved 'APK pins and locks'
write agent/issue-12-345 "$agent"
approved 'agent fix inside one image'
write agent/issue-12-345 "$agent" . '.[0].author = null | .[0].commit.author.email = "tektum[bot]@users.noreply.github.com"'
approved 'agent commit known only by its email'

write renovate-apk/imagesbuf-apk "$apk" '.user.login = "someone"'
refused 'another author' 'author is not tektum[bot]'
write renovate-apk/imagesbuf-apk "$apk" '.head.repo.full_name = "fork/repo"'
refused 'a fork' 'from this repository'
write renovate-apk/imagesbuf-apk "$apk" '.draft = true'
refused 'a draft' 'ready pull request'
write renovate-apk/imagesbuf-apk "$apk" . '.[0].author.login = "someone" | .[0].commit.author.email = "a@b.c"'
refused 'a commit by a person' 'not written by tektum[bot]'
write renovate-apk/imagesbuf-apk "$apk" . '.[0].parents = [{}, {}]'
refused 'a merge commit' 'is a merge'
# An agent retry adds commits; each must be a single-parent commit by the bot.
write agent/issue-12-345 "$agent" '.commits = 2' '[.[0] | .sha = "first"] + .'
approved 'an agent fix with a retry commit'
write agent/issue-12-345 "$agent" '.commits = 2' '[.[0] | .sha = "first" | .author.login = "someone" | .commit.author.email = "a@b.c"] + .'
refused 'an earlier commit by a person' 'not written by tektum[bot]'
# Forged author fields without a bot-started run are not proof of a bot push.
write agent/issue-12-345 "$agent" '.commits = 2' '[.[0] | .sha = "first"] + .' 'map(select(.head_sha != "first"))'
refused 'an earlier commit with no bot run' 'not pushed by tektum[bot]'
write agent/issue-12-345 "$agent" '.commits = 2' '[.[0] | .sha = "first"] + .' 'map(if .head_sha == "first" then .actor.login = "someone" else . end)'
refused 'an earlier commit pushed by a person' 'not pushed by tektum[bot]'
write agent/issue-12-345 "$agent" '.commits = 2' '[.[0] | .sha = "first" | .parents = [{}, {}]] + .'
refused 'an earlier merge commit' 'is a merge'
write agent/issue-12-345 "$agent" '.commits = 2' '. + [.[0] | .sha = "later"]'
refused 'a head that is not the last commit' 'the head is not abc123 any more'
write agent/issue-12-345 "$agent" '.commits = 3' '[.[0] | .sha = "first"] + .'
refused 'an incomplete agent commit list' 'more than one commit'
write renovate-apk/imagesbuf-apk "$apk" '.commits = 2' '[.[0] | .sha = "first"] + .'
refused 'a second commit on an APK update' 'more than one commit'
write renovate-apk/imagesbuf-apk "$apk" '.commits = 2'
refused 'an incomplete commit list' 'more than one commit'
# A push after the one that started the run is never approved on the strength of the earlier one.
write renovate-apk/imagesbuf-apk "$apk" '.head.sha = "def456"'
refused 'a head that moved' 'the head is not abc123 any more'
write renovate-apk/imagesbuf-apk "$apk" . '.[0].sha = "def456"'
refused 'a commit list of another head' 'the head is not abc123 any more'
write renovate-apk/imagesbuf-apk "$apk" '.changed_files = 9'
refused 'an incomplete file list' 'incomplete'
write renovate-apk/imagesbuf-apk '["images/buf/apko.yaml","images/buf/melange.yaml"]'
refused 'an APK update that edits a recipe' 'only apko.yaml'
write renovate-apk/imagesbuf-apk '["images/buf/apko.yaml",".github/workflows/build.yaml"]'
refused 'an APK update that edits a workflow' 'only apko.yaml'

write agent/issue-12-345 '["images/crane/melange.yaml","images/restic/melange.yaml"]'
refused 'an agent fix across two images' 'inside one image'
write agent/issue-12-345 '["images/crane/melange.yaml","scripts/build_candidate.sh"]'
refused 'an agent fix that edits a shared script' 'inside one image'
write agent/issue-12-345 '["images/crane/melange.yaml","images/crane/tests/smoke.sh"]'
refused 'an agent fix that edits the smoke test' 'changes an image test'
write agent/issue-12-345 '["images/crane/tests/smoke.sh"]'
refused 'an agent fix of tests alone' 'changes an image test'
# .grype.yaml may only gain lines; publish_agent_outcome.sh checks what the lines are.
ignore='{"filename":".grype.yaml","status":"modified","additions":7,"deletions":0}'
write agent/issue-12-345 "[$ignore]"
approved 'an agent fix that only adds an ignore'
write agent/issue-12-345 "[\"images/crane/melange.yaml\",$ignore]"
approved 'an agent fix with an ignore'
write agent/issue-12-345 "[${ignore/\"deletions\":0/\"deletions\":1}]"
refused 'an agent fix that edits an ignore' 'only add .grype.yaml ignores'
write agent/issue-12-345 "[${ignore/modified/removed}]"
refused 'an agent fix that deletes .grype.yaml' 'only add .grype.yaml ignores'
write agent/issue-12-345 "[\"images/crane/melange.yaml\",\"images/restic/melange.yaml\",$ignore]"
refused 'an agent fix with an ignore across two images' 'inside one image'
crane() { printf '[{"filename":"images/crane/melange.yaml","additions":150,"deletions":%s}%s]' "$1" "${2:-}"; }
write agent/issue-12-345 "$(crane 51)"
refused 'a large agent fix' 'over 200 changed lines'
write agent/issue-12-345 "$(crane 50)"
approved 'an agent fix at the size limit'
# Lock lines count: nothing proves an agent's lock was regenerated rather than hand-written.
write agent/issue-12-345 "$(crane 50 ',{"filename":"images/crane/apko.lock.json","additions":1,"deletions":0}')"
refused 'a lock edit past the limit' 'over 200 changed lines'

write apko-lock/images-buf "$apk"
refused 'a branch of another automation' 'not a trusted bot branch'
write agent/issue-12 "$agent"
refused 'a hand-made agent branch' 'not a trusted bot branch'

printf 'passed scripts/test_validate_bot_pr.sh\n'
