#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
context=${1:?usage: build_candidate.sh CONTEXT BUILD_NAME FLAVOR TRACK VERSION}
build_name=${2:?usage: build_candidate.sh CONTEXT BUILD_NAME FLAVOR TRACK VERSION}
flavor=${3:?usage: build_candidate.sh CONTEXT BUILD_NAME FLAVOR TRACK VERSION}
track=${4:?usage: build_candidate.sh CONTEXT BUILD_NAME FLAVOR TRACK VERSION}
version=${5:?usage: build_candidate.sh CONTEXT BUILD_NAME FLAVOR TRACK VERSION}
output="dist/${build_name}"
candidate="local/verity-${build_name}:${GITHUB_SHA}"

ensure_image_history() {
  local image=$1 image_arch=$2
  if ! docker image history "$image" >/dev/null 2>&1; then
    local archive
    archive=$(mktemp)
    if ! docker image save "$image" --output "$archive"; then
      rm -f "$archive"
      return 1
    fi
    if ! sudo ctr -a /run/containerd/containerd.sock -n moby images import \
      --platform "linux/$image_arch" --snapshotter overlayfs "$archive"; then
      rm -f "$archive"
      return 1
    fi
    rm -f "$archive"
    docker image history "$image" >/dev/null
  fi
}

mkdir -p "${output}/sbom"

if [[ "$track" == wolfi ]]; then
  mkdir -p "${output}/apko-sbom"
  config="${context}/apko.yaml"
  lockfile="${context}/apko.lock.json"
  if [[ "$flavor" != plain && -f "${context}/${flavor}.apko.yaml" ]]; then
    config="${context}/${flavor}.apko.yaml"
    lockfile="${context}/${flavor}.apko.lock.json"
    [[ -f "${context}/${flavor}-wrapper.apko.yaml" ]] && config="${context}/${flavor}-wrapper.apko.yaml"
  fi
  template=$config
  [[ -f "$template" ]]
  recipe="${context}/melange.yaml"
  [[ -f "${context}/${flavor}.melange.yaml" ]] && recipe="${context}/${flavor}.melange.yaml"
  if [[ -f "$recipe" ]]; then
    key_dir=$(mktemp -d)
    # An APKINDEX signature embeds the signing key's file name and apk resolves
    # it by that name, so the native arm64 key must be generated under its own.
    key="$key_dir/melange.rsa"
    [[ -z "${NATIVE_ARM64_ONLY:-}" ]] || key="$key_dir/melange-arm64.rsa"
    config=$(mktemp)
    trap 'rm -rf "$key_dir"; rm -f "$config"' EXIT
    mkdir -p "${output}/packages"
    melange keygen "$key"
    # go/remediate reads the shared untagged-module allowlist from the build
    # environment. Single quotes keep the JSON literal for melange's env parser.
    go_policy="$key_dir/go-untagged-release-modules.env"
    go_policy_json=$(jq -c . "$root/pipelines/go/untagged-release-modules.json")
    printf "GO_UNTAGGED_RELEASE_MODULES='%s'\n" "${go_policy_json//\'/\\u0027}" >"$go_policy"
    # Melange accepts only one env file; flavor values override policy values.
    [[ ! -f "${context}/${flavor}.env" ]] || cat "${context}/${flavor}.env" >>"$go_policy"
    melange_args=(--runner docker --signing-key "$key" \
      --out-dir "${output}/packages" --generate-provenance \
      --pipeline-dir "$root/pipelines" --env-file "$go_policy")
    # arm64 compiles natively in its own job; its signed packages arrive in
    # PREBUILT_ARM64 and are trusted through that job's key, appended to the keyring.
    melange_arches=(amd64 arm64)
    [[ -z "${PREBUILT_ARM64:-}" ]] || melange_arches=(amd64)
    [[ -z "${NATIVE_ARM64_ONLY:-}" ]] || melange_arches=(arm64)
    for arch in "${melange_arches[@]}"; do
      melange build "$recipe" --arch "$arch" "${melange_args[@]}"
    done
    if [[ -n "${NATIVE_ARM64_ONLY:-}" ]]; then
      cp "$key.pub" "${output}/packages/melange-arm64.rsa.pub"
      exit
    fi
    keyring=()
    if [[ -n "${PREBUILT_ARM64:-}" ]]; then
      cp -R "${PREBUILT_ARM64}/." "${output}/packages/"
      keyring=(--keyring-append "${output}/packages/melange-arm64.rsa.pub")
    fi
    godebug=fips140=off
    [[ "$flavor" == fips ]] && godebug=fips140=only
    sed -e "s|@LOCAL_REPOSITORY@|$(realpath "${output}/packages")|" \
      -e "s|@LOCAL_KEY@|$key.pub|" -e "s|@GODEBUG@|$godebug|" \
      -e "s|@REPOSITORY_KEY@|$root/packages/keys/verity-apk-2026.rsa.pub|" \
      "$template" > "$config"
    apko show-config "$config" >/dev/null
    apko lock "$config" --arch amd64,arm64 "${keyring[@]}" --output "${output}/apko.lock.json"
  else
    apko show-config "$config" >/dev/null
    cp "$lockfile" "${output}/apko.lock.json"
    keyring=()
  fi
  apko build "$config" "$candidate" "${output}/image.tar" \
    --arch amd64,arm64 "${keyring[@]}" --lockfile "${output}/apko.lock.json" --sbom-path "${output}/apko-sbom"
  docker load < "${output}/image.tar"
  for arch in amd64 arm64; do
    syft "docker:${candidate}-${arch}" -o "spdx-json=${output}/sbom/sbom-${arch}.spdx.json" \
      -o "json=${output}/syft-${arch}.json"
    [[ ! -f "$recipe" ]] || python3 "$root/scripts/scan_identity.py" "$context" "$recipe" \
      "${output}/sbom/sbom-${arch}.spdx.json" "${output}/syft-${arch}.json"
  done
  printf '%s\n' "${output}/apko.lock.json" > "${output}/evidence-path"
  exit
fi

image=$(awk '$1 == "image:" {print $2}' "${context}/source.yaml")
pinned=$(awk '$1 == "digest:" {print $2}' "${context}/source.yaml")
npm_version=$(awk '$1 == "npm-version:" {print $2}' "${context}/source.yaml")
digest=$pinned

  jq -n --arg image "$image" --arg pinned "$pinned" --arg resolved "$digest" \
  --arg version "$version" \
  '{image:$image,pinnedDigest:$pinned,resolvedDigest:$resolved,version:$version}' \
  > "${output}/source-resolved.json"

repository=${image%:*}
# An image can hold back a library from the Copa step below, for example a version its
# post-patch.Dockerfile pins on purpose. The image gate scans with Grype and never reads this.
library_config=()
[[ ! -f "${context}/trivy-library.yaml" ]] || library_config=(--config "${context}/trivy-library.yaml")
index=$(docker buildx imagetools inspect "${repository}@${digest}" --raw)
for arch in amd64 arm64; do
  upstream="${candidate}-upstream-${arch}"
  patched="${candidate}-${arch}"
  report="${output}/trivy-${arch}.json"
  library_report="${output}/trivy-library-${arch}.json"
  child=$(jq -r --arg arch "$arch" '
    .manifests[] | select(.platform.os == "linux" and .platform.architecture == $arch) | .digest' <<<"$index")
  [[ "$child" == sha256:* ]]
  docker pull "${repository}@${child}"
  docker tag "${repository}@${child}" "$upstream"
  trivy image --image-src docker --scanners vuln --pkg-types os --ignore-unfixed \
    --format json --output "$report" "$upstream"
  updates=$(jq '[.Results[]?.Vulnerabilities[]?] | length' "$report")
  if [[ "$updates" -eq 0 ]]; then
    docker tag "$upstream" "$patched"
  else
    copa patch --image "$upstream" --report "$report" --tag "${GITHUB_SHA}-${arch}" \
      --addr docker:// --timeout 20m --progress plain
    source_repository=${upstream%:*}
    docker tag "${source_repository}:${GITHUB_SHA}-${arch}" "$patched"
  fi
  if [[ -f "${context}/post-patch.Dockerfile" ]]; then
    post_patched="${candidate}-post-${arch}"
    docker build --platform "linux/$arch" --provenance=false --build-arg "BASE=$patched" \
      --tag "$post_patched" --file "${context}/post-patch.Dockerfile" "$context"
    docker tag "$post_patched" "$patched"
  fi
  if [[ -n "$npm_version" ]]; then
    npm_patched="${candidate}-npm-${arch}"
    docker build --build-arg BASE="$patched" --build-arg NPM_VERSION="$npm_version" \
      --tag "$npm_patched" - <<'EOF'
ARG BASE
FROM ${BASE}
ARG NPM_VERSION
RUN npm install --global "npm@${NPM_VERSION}" --ignore-scripts
EOF
    docker tag "$npm_patched" "$patched"
  fi
  if grep -Eq '^[[:space:]]*gosu-' "${context}/source.yaml"; then
    gosu_patched="${candidate}-gosu-${arch}"
    scripts/replace_gosu.sh "${context}/source.yaml" "$arch" "$patched" "$gosu_patched"
    docker tag "$gosu_patched" "$patched"
  fi
  ensure_image_history "$patched" "$arch"
  trivy image --image-src docker --scanners vuln --pkg-types library --ignore-unfixed \
    "${library_config[@]}" --format json --output "$library_report" "$patched"
  library_updates=$(jq '[.Results[]?.Vulnerabilities[]?] | length' "$library_report")
  if [[ "$library_updates" -ne 0 ]]; then
    library_source="${candidate}-library-${arch}"
    docker tag "$patched" "$library_source"
    COPA_EXPERIMENTAL=1 copa patch --image "$library_source" --report "$library_report" \
      --tag "${GITHUB_SHA}-library-${arch}" --pkg-types library --library-patch-level patch \
      --addr docker:// --timeout 20m --progress plain
    library_repository=${library_source%:*}
    docker tag "${library_repository}:${GITHUB_SHA}-library-${arch}" "$patched"
  fi
  ensure_image_history "$patched" "$arch"
  syft "docker:${patched}" -o "spdx-json=${output}/sbom/sbom-${arch}.spdx.json"
done

cp "${output}/sbom/sbom-amd64.spdx.json" "${output}/sbom/sbom-index.spdx.json"
printf '%s\n' "${output}/source-resolved.json" > "${output}/evidence-path"
