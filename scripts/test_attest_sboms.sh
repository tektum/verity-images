#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin" "$work/sboms"
printf '%s\n' '{"name":"index","packages":[{"name":"index-only"}]}' > "$work/sboms/sbom-index.spdx.json"
printf '%s\n' '{"name":"x86","packages":[{"name":"crossbeam-epoch"}]}' > "$work/sboms/sbom-amd64.spdx.json"
printf '%s\n' '{"name":"arm","packages":[{"name":"google.golang.org/grpc"}]}' > "$work/sboms/sbom-arm64.spdx.json"

# The fake registry silently drops $LOSE's record: once, or always with $LOSE_ALWAYS.
cat > "$work/bin/cosign" <<'EOF'
#!/bin/bash
set -euo pipefail
command=$1
printf '%q ' "$@" >> "$COSIGN_LOG"
case $command in
  sign) touch "$REGISTRY/signature" ;;
  attest)
    while [[ "$1" != --predicate ]]; do shift; done
    name=$(jq -r .name "$2")
    printf 'name=%s package=%s ' "$name" "$(jq -r '.packages[0].name' "$2")" >> "$COSIGN_LOG"
    if [[ -n "${LOSE:-}" && "$name" == *"$LOSE" && ! -e "$REGISTRY/lost" ]]; then
      [[ -n "${LOSE_ALWAYS:-}" ]] || touch "$REGISTRY/lost"
    else
      jq -c '{payload: ({predicate: {name}} | tojson | @base64)}' "$2" >> "$REGISTRY/attestations"
    fi
    ;;
  verify) [[ -e "$REGISTRY/signature" ]] ;;
  verify-attestation)
    if [[ -e "$REGISTRY/stale" ]]; then rm "$REGISTRY/stale"; exit 1; fi
    cat "$REGISTRY/attestations"
    ;;
esac
printf '\n' >> "$COSIGN_LOG"
EOF
chmod +x "$work/bin/cosign"
export COSIGN_LOG=$work/cosign.log REGISTRY=$work/registry
export GITHUB_SHA=0123456789abcdef ATTEST_RETRY_SECONDS=0

attest() {
  rm -rf "$REGISTRY" "$COSIGN_LOG"
  mkdir "$REGISTRY"
  PATH="$work/bin:$PATH" \
    "$root/scripts/attest_sboms.sh" ghcr.io/tektum/demo sha256:123 "$work/sboms"
}
check() {
  PATH="$work/bin:$PATH" \
    "$root/scripts/attest_sboms.sh" ghcr.io/tektum/demo sha256:123 "$work/sboms" --check
}

attest
[[ $(grep -Ec '^(sign|attest) ' "$COSIGN_LOG") -eq 3 ]]
grep -Fq 'sign --yes ghcr.io/tektum/demo@sha256:123' "$COSIGN_LOG"
grep -Fq 'name=x86-verity-platform-amd64' "$COSIGN_LOG"
grep -Fq 'name=arm-verity-platform-arm64' "$COSIGN_LOG"
grep -Fq 'package=crossbeam-epoch' "$COSIGN_LOG"
grep -Fq 'package=google.golang.org/grpc' "$COSIGN_LOG"
if grep -Fq 'sbom-index.spdx.json' "$COSIGN_LOG"; then
  printf 'index SBOM was attested\n' >&2
  exit 1
fi

# A platform record the registry lost is attached again.
LOSE=amd64 attest
[[ $(grep -c '^attest ' "$COSIGN_LOG") -eq 4 ]]

# The check survives one stale read, fails on a dropped platform and attaches nothing.
check
touch "$REGISTRY/stale"
check
sed -i 1d "$REGISTRY/attestations"
sed -i 1d "$REGISTRY/attestations"
if check; then
  printf 'a record lost after attaching was accepted\n' >&2
  exit 1
fi
[[ $(grep -c '^attest ' "$COSIGN_LOG") -eq 4 ]]

# A platform record that never appears fails the publish.
if LOSE=amd64 LOSE_ALWAYS=1 attest; then
  printf 'a missing platform SBOM was accepted\n' >&2
  exit 1
fi
[[ $(grep -c '^attest ' "$COSIGN_LOG") -eq 6 ]]

rm "$work/sboms/sbom-arm64.spdx.json"
if attest; then
  printf 'one platform SBOM was accepted\n' >&2
  exit 1
fi
