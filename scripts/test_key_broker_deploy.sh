#!/usr/bin/env bash
# apps/shutterflow/scripts/key-broker-deploy.sh against a fake docker: success, rollback, refusals.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEPLOY="${ROOT}/apps/shutterflow/scripts/key-broker-deploy.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin" "$TMP/src/apps/key-broker"
touch "$TMP/src/apps/key-broker/Dockerfile"

# The fake keeps one container whose image is in $TMP/image; an image named in $TMP/bad never gets healthy.
cat >"$TMP/bin/docker" <<'FAKE'
#!/usr/bin/env bash
case "$1" in
  ps) echo c1 ;;
  inspect)
    image="$(cat "$FAKE/image")"
    health=healthy
    grep -qxF "$image" "$FAKE/bad" && health=unhealthy
    case "$3" in *Health*) echo "$image running $health" ;; *) echo "$image" ;; esac ;;
  compose)
    echo "$SHUTTERFLOW_KEY_BROKER_IMAGE" >"$FAKE/image"
    echo "$*" >>"$FAKE/compose.log"
    ! grep -qxF "$SHUTTERFLOW_KEY_BROKER_IMAGE" "$FAKE/bad" ;;
  login) cat >"$FAKE/login.log" ;;
  *) echo "$1" >>"$FAKE/other.log" ;;
esac
FAKE
chmod +x "$TMP/bin/docker"

ref() { echo "rollhook.jkrumm.com/shutterflow-key-broker:$1"; }
old="$(printf 'a%.0s' {1..40})"
new="$(printf 'b%.0s' {1..40})"

reset() { ref "$old" >"$TMP/image"; : >"$TMP/bad"; rm -f "$TMP/compose.log" "$TMP/other.log" "$TMP/login.log"; }
run() { rc=0; FAKE="$TMP" PATH="$TMP/bin:$PATH" ROLLHOOK_PUSH_TOKEN=x "$DEPLOY" "$1" "$TMP/src" >"$TMP/out" 2>&1 || rc=$?; }
fail() { echo "FAIL: $1"; cat "$TMP/out"; exit 1; }
running() { [ "$(cat "$TMP/image")" = "$(ref "$1")" ] || fail "$2: wrong image $(cat "$TMP/image")"; }

reset; run "$new"
[ "$rc" -eq 0 ] || fail "good tag: rc=$rc"
running "$new" "good tag"
[ "$(cat "$TMP/login.log")" = x ] || fail "good tag: did not log in with ROLLHOOK_PUSH_TOKEN"
grep -q -- '--no-deps --wait .* shutterflow-key-broker$' "$TMP/compose.log" || fail "good tag: compose not scoped to the broker"

reset; ref "$new" >"$TMP/bad"; run "$new"
[ "$rc" -ne 0 ] || fail "bad tag: exited 0"
running "$old" "bad tag"

reset; run "$old"
[ "$rc" -eq 0 ] || fail "same tag: rc=$rc"
[ ! -e "$TMP/compose.log" ] && [ ! -e "$TMP/other.log" ] || fail "same tag: built or recreated"

reset; rc=0
FAKE="$TMP" PATH="$TMP/bin:$PATH" ROLLHOOK_PUSH_TOKEN=x SHUTTERFLOW_SRC_DIR="$TMP/src" \
  "${ROOT}/apps/shutterflow/scripts/key-broker-image.sh" "$old" >"$TMP/out" 2>&1 || rc=$?
[ "$rc" -ne 0 ] && [ ! -e "$TMP/other.log" ] || fail "serving tag: rebuilt"

reset; run "latest"
[ "$rc" -ne 0 ] || fail "non-sha tag: accepted"
[ ! -e "$TMP/compose.log" ] && [ ! -e "$TMP/other.log" ] || fail "non-sha tag: built or recreated"

# RollHook rolls the share server with a service-less `compose up`: only the profile keeps it off the broker.
grep -q '^    profiles: \[key-broker\]$' <<<"$(sed -n '/^  shutterflow-key-broker:$/,$p' "${ROOT}/apps/shutterflow/compose.yml")" ||
  fail "broker has no compose profile: the share rollout would pull its image"

echo "OK: key broker deploy"
