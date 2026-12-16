#!/usr/bin/env bash
# clickstack-snapshot.sh snapshot mode against a stub docker: one snapshot is kept, and a failing tar still
# starts clickstack again, removes the partial snapshot and keeps the previous one.
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/clickstack-snapshot.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin" "$tmp/home" "$tmp/marker"

cat >"$tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$STUB_LOG"
case "$*" in
"inspect -f {{.State.Running}} clickstack") echo true ;;
"inspect -f {{.Config.Image}} clickstack") echo clickhouse/clickstack-all-in-one:9.9.9 ;;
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

echo "OK: clickstack snapshot keeps one snapshot and restarts after a failure"
