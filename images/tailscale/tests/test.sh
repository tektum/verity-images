#!/bin/sh
set -eu

image=${1:?usage: test.sh IMAGE}
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
boot=verity-tailscale-boot-$$
daemon=verity-tailscale-daemon-$$

cleanup() {
  docker rm -f "$boot" "$daemon" >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM

fail() {
  printf '%s\n' "$1" >&2
  exit 1
}

# Poll the LocalAPI over the daemon socket until the backend reaches NeedsLogin.
wait_needs_login() {
  container=$1
  socket=$2
  state=
  attempt=0
  while [ "$attempt" -lt 30 ]; do
    state=$(docker exec "$container" tailscale --socket "$socket" status --json 2>/dev/null \
      | sed -n 's/^[[:space:]]*"BackendState": "\([A-Za-z]*\)",*$/\1/p') || true
    [ "$state" != NeedsLogin ] || return 0
    attempt=$((attempt + 1))
    sleep 1
  done
  docker logs "$container" >&2 || true
  fail "$container: BackendState is '$state', want NeedsLogin"
}

user=$(docker image inspect -f '{{.Config.User}}' "$image")
test "$user" = 65532 || fail "image user is $user, want 65532"

# The binary comes from the reviewed lock, so a lock refresh needs no test edit,
# and the published tag is the metadata stream, so a lock that leaves it fails here.
expected_version=$(jq -r '[.contents.packages[] | select(.name == "tailscale") | .version]
  | unique | if length == 1 then .[0] | sub("-r[0-9]+$"; "") else empty end' \
  "$here/../apko.lock.json")
[ -n "$expected_version" ] || fail 'could not read the locked tailscale version'
stream=$(sed -n 's/^versions:[[:space:]]*\[\([^]]*\)\][[:space:]]*$/\1/p' "$here/../metadata.yaml")
[ -n "$stream" ] || fail 'could not read the metadata version stream'
case "$expected_version" in
  "$stream".*) ;;
  *) fail "locked tailscale $expected_version is outside the published $stream stream" ;;
esac

version=$(docker run --rm --entrypoint /usr/bin/tailscale "$image" version)
case "$version" in
  "$expected_version"*) ;;
  *) fail "unexpected tailscale version output: $version, want $expected_version" ;;
esac

# Default entrypoint: containerboot starts tailscaled in userspace networking mode
# without any capability or tun device, and waits for login with no auth key.
docker run -d --name "$boot" --network none -e TS_USERSPACE=true "$image" >/dev/null
wait_needs_login "$boot" /tmp/tailscaled.sock

# tailscaled directly, as non-root, userspace networking, in-memory state.
docker run -d --name "$daemon" --network none --entrypoint /usr/bin/tailscaled "$image" \
  --tun=userspace-networking --state=mem: --socket=/tmp/ts.sock >/dev/null
wait_needs_login "$daemon" /tmp/ts.sock

# A logged-out node has no tailnet address; the CLI must say so for the NeedsLogin
# reason, so a crashed daemon or missing socket cannot pass as "no address".
if output=$(docker exec "$daemon" tailscale --socket /tmp/ts.sock ip -4 2>&1); then
  fail "logged-out node unexpectedly reported a tailnet address: $output"
fi
case "$output" in
  *[Nn]'o current Tailscale IPs; state: NeedsLogin'*) ;;
  *) fail "unexpected logged-out address output: $output" ;;
esac
running=$(docker inspect -f '{{.State.Running}}' "$daemon")
test "$running" = true || fail 'tailscaled exited after reaching NeedsLogin'

printf 'SMOKE PASS image=%s\n' "$image"
