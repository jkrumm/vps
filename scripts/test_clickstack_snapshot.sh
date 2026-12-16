#!/usr/bin/env bash
# clickstack-snapshot.sh against a stub docker. snapshot: one snapshot is kept, and a failing tar still starts
# clickstack again, removes the partial snapshot and keeps the previous one. restore-dev: refused on the VPS;
# Mongo is muted in a scratch volume before the dev volume is touched.
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/clickstack-snapshot.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin" "$tmp/home" "$tmp/marker"

cat >"$tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$STUB_LOG"
case "$*" in
"inspect -f {{.State.Running}} clickstack") echo "${STUB_RUNNING:-true}" ;;
*mongod*) [ -z "${STUB_MUTE_FAIL:-}" ] || exit 1 ;;
ps\ *) ;;
"inspect -f {{.Config.Image}} clickstack") echo clickhouse/clickstack-all-in-one:9.9.9 ;;
run\ *-i\ *clickstack-ch-data:*) [ -z "${STUB_FAIL_UNPACK:-}" ] || exit 1; echo data ;;
run\ *clickstack-ch-data:*) [ -z "${STUB_FAIL:-}" ] || exit 1; echo data ;;
run\ *) echo data ;;
esac
EOF
chmod +x "$tmp/bin/docker"

snapshot() {
  : >"$tmp/log"
  HOME="$tmp/home" PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/log" CLICKSTACK_VPS_MARKER="$tmp/marker" \
    "$script" snapshot >"$tmp/out" 2>&1
}

fail() {
  echo "FAIL: $*" >&2
  cat "$tmp/out" "$tmp/log" >&2
  exit 1
}

root="$tmp/home/clickstack-snapshots"

mkdir -p "$root/20000101T000000Z"
touch "$root/20000101T000000Z/SHA256SUMS"
snapshot || fail "snapshot exited non-zero"
[ "$(ls "$root" | wc -l)" -eq 1 ] || fail "expected one snapshot, got: $(ls "$root")"
dir="$root/$(ls "$root")"
[ "$(cat "$dir/TAG")" = 9.9.9 ] || fail "TAG is not the running tag"
[ -s "$dir/SHA256SUMS" ] && [ -f "$dir/clickstack-db.tar" ] && [ -f "$dir/clickstack-ch-data.tar" ] || fail "incomplete snapshot"
[ "$(grep -n 'stop clickstack' "$tmp/log" | cut -d: -f1)" -lt "$(grep -n '^run ' "$tmp/log" | head -1 | cut -d: -f1)" ] || fail "tar before stop"
grep -q 'up -d --no-recreate .*--wait' "$tmp/log" || fail "clickstack not started"

sleep 1 # the directory name is the UTC second
if STUB_FAIL=1 snapshot; then fail "a failing tar must exit non-zero"; fi
grep -q 'up -d --no-recreate .*--wait' "$tmp/log" || fail "clickstack not started after a failure"
[ "$(ls "$root")" = "$(basename "$dir")" ] || fail "the previous snapshot must be the only one left: $(ls "$root")"

restore() { # <VPS marker dir>
  : >"$tmp/log"
  HOME="$tmp/home" PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/log" STUB_RUNNING=false CLICKSTACK_VPS_MARKER="$1" \
    "$script" restore-dev "$dir" >"$tmp/out" 2>&1
}
line() { grep -n -e "$1" "$tmp/log" | head -1 | cut -d: -f1; }
replaced='vps_clickstack-db:/v '

if restore "$tmp/marker"; then fail "restore-dev must refuse on the VPS"; fi
[ ! -s "$tmp/log" ] || fail "restore-dev touched docker on the VPS"

restore "$tmp/no-marker" || fail "restore-dev exited non-zero"
[ "$(line mongod)" -lt "$(line "$replaced")" ] || fail "the dev Mongo volume was touched before the webhooks were muted"
grep -q 'vps_clickstack-db-staged:/from:ro' "$tmp/log" || fail "the muted copy was not used"
if grep -e "-i .*$replaced" "$tmp/log" >/dev/null; then fail "a prod tar was unpacked straight into the dev Mongo volume"; fi

sleep 1
if STUB_MUTE_FAIL=1 restore "$tmp/no-marker"; then fail "a failing mute must exit non-zero"; fi
[ -z "$(line "$replaced")" ] || fail "a failing mute must leave the dev Mongo volume alone"
grep -q 'volume rm -f vps_clickstack-db-staged' "$tmp/log" || fail "the scratch volume was left behind"

sleep 1
if STUB_FAIL_UNPACK=1 restore "$tmp/no-marker"; then fail "a failing unpack must exit non-zero"; fi
grep -q 'half replaced' "$tmp/out" || fail "a half replaced dev stack was not reported"

: >"$tmp/log"
CLICKSTACK_VOLUME_PREFIX=vps_ PATH="$tmp/bin:$PATH" STUB_LOG="$tmp/log" "$script" plan-restore "$dir" >"$tmp/out"
[ ! -s "$tmp/log" ] || fail "plan-restore ran docker"
grep -q 'clickstack-all-in-one:9.9.9.*point every webhook in vps_clickstack-db-staged.*cp -a' "$tmp/out" || fail "the plan does not show the restore's own order"

echo "OK: clickstack snapshot keeps one snapshot and restarts after a failure; restore-dev mutes first"
