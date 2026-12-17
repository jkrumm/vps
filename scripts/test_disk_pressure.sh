#!/usr/bin/env bash
# Proves scripts/disk-pressure.sh: silent below the line; over it, only caches, unused prod images and
# stale runner containers go: no volume prune, no prod container, no runner image, no young container
# or buildx builder; a failing step does not stop the others.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
fail=0
root=$(mktemp -d); trap 'rm -rf "$root"' EXIT

cat > "$root/docker" <<'STUB'
#!/usr/bin/env bash
echo "${0##*/} $*" >> "$CALLS"
case "$1" in
  ps) printf 'old\nyoung\nbuilder\ngone\n' ;;
  inspect)
    case "$4" in
      old) echo '2026-01-01T00:00:00.5Z /hung_test' ;;
      young) echo '2026-01-03T00:00:00.5Z /running_job' ;;
      builder) echo '2026-01-01T00:00:00.5Z /buildx_buildkit_x0' ;;
      *) exit 1 ;;
    esac ;;
  *) echo 'Total: 1GB' ;;
esac
STUB
chmod +x "$root/docker"
cp "$root/docker" "$root/runner-docker"
cat > "$root/prune-images" <<'STUB'
#!/usr/bin/env bash
echo "prune-images $*" >> "$CALLS"
[ -z "${FAIL_IMAGE:-}" ] || { echo 'a prune operation is already running'; exit 1; }
echo 'prune-images: older than 12 h: removed 0, failed 0, kept 0'
STUB
chmod +x "$root/prune-images"

run() { # used_pct
  : > "$root/calls"
  CALLS="$root/calls" USED_PCT="$1" DOCKER="$root/docker" RUNNER_DOCKER="$root/runner-docker" PRUNE_IMAGES="$root/prune-images" \
    STALE_BEFORE=2026-01-02T00:00:00 bash "$here/disk-pressure.sh" >"$root/out" 2>&1
}
bad() { echo "✗ $1" >&2; cat "$root/out" "$root/calls" >&2; fail=1; }
called() { grep -qx "$1" "$root/calls" || bad "expected call: $1"; }

run 81 || bad "below the line: non-zero exit"
[ ! -s "$root/calls" ] && [ ! -s "$root/out" ] || bad "below the line: not silent"

run 82 || bad "at the line: non-zero exit"
called "docker builder prune -af --max-used-space 3GB"
called "prune-images --older-than 12"
called "runner-docker builder prune -af --max-used-space 3GB"
called "runner-docker rm -f old"
[ "$(grep -c ' rm ' "$root/calls")" = 1 ] || bad "only the stale container may be removed"
! grep -Eq 'volume|system prune|container prune|^docker (rm|ps|image)|^runner-docker image' "$root/calls" || bad "a forbidden call"
grep -q 'runners removed container hung_test' "$root/out" || bad "no log line for the removed container"

FAIL_IMAGE=1 run 90 && bad "a failed step must exit non-zero"
called "runner-docker builder prune -af --max-used-space 3GB"
grep -q 'prod images: FAILED' "$root/out" || bad "no FAILED line"

[ "$fail" -eq 0 ] && echo "OK: disk-pressure"
exit "$fail"
