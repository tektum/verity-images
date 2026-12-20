#!/bin/bash
# Decide whether a pull request from the repository's own bot may be approved
# without a person. It prints the head commit to approve, or fails with the reason.
#
# Two classes pass, both written by tektum[bot] on a branch of this repository:
#   renovate-apk/*      exact Wolfi APK pins and their regenerated APKO locks
#   agent/issue-N-RUN   a maintenance agent fix inside one image, package or
#                       patched directory, at most 200 changed lines, that
#                       leaves the image's own tests alone. It may also add
#                       lines to .grype.yaml: publish_agent_outcome.sh admits
#                       only pinned ignores with a reason, and no line removed
#                       here means no ignore was edited or dropped.
# Everything else waits for a reviewer. This only decides who may approve: the
# required checks, resolved threads and the merge queue still gate the merge.
#
# A commit's author name and email prove nothing: anyone who can push can set
# them. The caller must therefore run only for a push that tektum[bot] made, and
# pass that push's head as EXPECTED_HEAD_SHA. A head that moved since is refused,
# and so is a Renovate pull request of more than one commit. An agent fix may
# carry the maintenance agent's retry commits, but only when every commit of the
# pull request is a non-merge commit written by tektum[bot] and every commit
# before the head has a Lint pull_request run that tektum[bot] itself started:
# author fields are forgeable, a run actor is not.
#
# usage: REPOSITORY=owner/repo EXPECTED_HEAD_SHA=sha validate_bot_pr.sh pull.json commits.json files.json runs.json
# runs.json is the list of Lint runs of the pull request's earlier commits.
set -euo pipefail

repository=${REPOSITORY:?REPOSITORY is required}
expected=${EXPECTED_HEAD_SHA:?EXPECTED_HEAD_SHA is required}

jq -ner --arg repository "$repository" --arg expected "$expected" \
  --slurpfile pull "$1" --slurpfile commits "$2" --slurpfile files "$3" --slurpfile runs "$4" '
  def refuse(reason): "::error title=Not approved::\(reason)\n" | halt_error(1);
  $pull[0] as $p | $commits[0] as $c | $files[0] as $f | $runs[0] as $r |
  [$f[] | .filename, (.previous_filename // empty)] as $paths |
  if $p.user.login != "tektum[bot]" or $p.user.type != "Bot" then
    refuse("the author is not tektum[bot]")
  elif $p.state != "open" or $p.draft or $p.base.ref != "main" or
      $p.head.repo.full_name != $repository then
    refuse("not an open, ready pull request to main from this repository")
  elif $p.commits < 1 or $p.commits != ($c | length) or
      ($p.commits > 1 and ($p.head.ref | test("^agent/issue-[0-9]+-[0-9]+$") | not)) then
    refuse("more than one commit: only a single commit that the bot pushed is approved")
  elif $p.head.sha != $expected or $c[-1].sha != $expected then
    refuse("the head is not \($expected) any more")
  elif any($c[]; (.parents | length) != 1 or
      (.author.login != "tektum[bot]" and
        .commit.author.email != "tektum[bot]@users.noreply.github.com")) then
    refuse("a commit is a merge or was not written by tektum[bot]")
  elif any($c[:-1][]; .sha as $sha | any($r[]; .head_sha == $sha and .event == "pull_request" and
      .actor.login == "tektum[bot]" and .triggering_actor.login == "tektum[bot]") | not) then
    refuse("an earlier commit was not pushed by tektum[bot]")
  elif ($f | length) == 0 or ($f | length) != $p.changed_files then
    refuse("the file list is empty or incomplete")
  elif $p.head.ref | startswith("renovate-apk/") then
    if all($paths[]; test("^images/.+/(?:[a-z0-9-]+\\.)?apko\\.(?:yaml|lock\\.json)$"))
    then $p.head.sha
    else refuse("an APK update may change only apko.yaml and apko.lock.json files") end
  elif $p.head.ref | test("^agent/issue-[0-9]+-[0-9]+$") then
    ([$paths[] | capture("^(?<dir>(?:images|packages|patched)/[^/]+)/").dir] | unique | length) as $dirs |
    any($paths[]; . == ".grype.yaml") as $grype |
    if $dirs > 1 or ($dirs == 0 and ($grype | not)) or
        any($paths[]; test("^(?:images|packages|patched)/[^/]+/") or . == ".grype.yaml" | not) then
      refuse("an agent fix must stay inside one image, package or patched directory")
    elif any($f[]; (.filename == ".grype.yaml" or .previous_filename == ".grype.yaml") and
        (.status != "modified" or .deletions > 0)) then
      refuse("an agent fix may only add .grype.yaml ignores")
    elif any($paths[]; test("/tests/")) then
      # The smoke test is what reviews an agent fix, and a change to tests alone builds nothing.
      refuse("an agent fix that changes an image test needs a reviewer")
    elif ([$f[] | .additions + .deletions] | add // 0) > 200 then
      # Lock lines count too: the agent cannot regenerate a lock, so nothing proves one is generated.
      refuse("an agent fix over 200 changed lines needs a reviewer")
    else $p.head.sha end
  else
    refuse("branch \($p.head.ref) is not a trusted bot branch")
  end'
