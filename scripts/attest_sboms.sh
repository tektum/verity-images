#!/bin/bash
set -euo pipefail

target=${1:?usage: attest_sboms.sh TARGET DIGEST SBOM_DIRECTORY [--check]}
digest=${2:?usage: attest_sboms.sh TARGET DIGEST SBOM_DIRECTORY [--check]}
directory=${3:?usage: attest_sboms.sh TARGET DIGEST SBOM_DIRECTORY [--check]}
mode=${4:-attach}
declare -A sboms=()
for sbom in "$directory"/sbom-*.spdx.json; do
  case ${sbom##*/} in
    sbom-index.spdx.json) continue ;;
    sbom-amd64.spdx.json | sbom-x86_64.spdx.json) arch=amd64 ;;
    sbom-arm64.spdx.json | sbom-aarch64.spdx.json) arch=arm64 ;;
    *) printf 'unsupported SBOM: %s\n' "$sbom" >&2; exit 2 ;;
  esac
  [[ -z ${sboms[$arch]:-} ]]
  sboms[$arch]=$sbom
done
[[ ${#sboms[@]} -eq 2 ]]

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for arch in amd64 arm64; do
  jq --arg arch "$arch" '.name += "-verity-platform-" + $arch' \
    "${sboms[$arch]}" > "$work/$arch.spdx.json"
done

certificate=(
  --certificate-identity 'https://github.com/tektum/verity-images/.github/workflows/publish.yaml@refs/heads/main'
  --certificate-oidc-issuer 'https://token.actions.githubusercontent.com'
  --certificate-github-workflow-sha "$GITHUB_SHA"
)
attached() {
  cosign verify "${certificate[@]}" "${target}@${digest}" >/dev/null &&
    cosign verify-attestation --type spdxjson "${certificate[@]}" \
      "${target}@${digest}" > "$work/attestations.json" &&
    jq --slurp --exit-status '
      [.[].payload | @base64d | fromjson | .predicate.name] as $names |
      all("amd64", "arm64"; . as $arch |
        any($names[]; endswith("-verity-platform-" + $arch)))
    ' "$work/attestations.json" >/dev/null
}

if [[ "$mode" == --check ]]; then
  # A stale read alone must not fail the publish. Do not attach again here: that
  # write could drop the provenance recorded since.
  for attempt in 1 2 3; do
    attached && exit 0
    [[ "$attempt" -eq 3 ]] || sleep $((attempt * ${ATTEST_RETRY_SECONDS:-15}))
  done
  printf '::error title=Attestation lost::%s@%s: the signature or a platform SBOM is missing.\n' \
    "$target" "$digest" >&2
  exit 1
fi

# GHCR has no referrers API, so every record is a read-modify-write of one tag.
# A stale read drops the records written before it while cosign reports success.
for attempt in 1 2 3; do
  cosign sign --yes "${target}@${digest}"
  for arch in amd64 arm64; do
    cosign attest --yes --type spdxjson --predicate "$work/$arch.spdx.json" "${target}@${digest}"
  done
  attached && exit 0
  printf '::warning title=Attestation lost::%s@%s: attempt %s is incomplete in the registry.\n' \
    "$target" "$digest" "$attempt"
  [[ "$attempt" -eq 3 ]] || sleep $((attempt * ${ATTEST_RETRY_SECONDS:-15}))
done
exit 1
