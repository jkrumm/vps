#!/usr/bin/env bash
# Proves scripts/prune-images.sh with a stub docker: removes unused images older than the cutoff; keeps
# RollHook's (any age), those a container uses (running or stopped) and young ones; a failed removal does
# not stop the rest; a failed listing removes nothing.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
fail=0
root=$(mktemp -d); trap 'rm -rf "$root"' EXIT

cat > "$root/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >> "$CALLS"
case "$1" in
  ps) [ -z "${FAIL_PS:-}" ] || { echo 'cannot list containers' >&2; exit 1; }; awk '{print $1}' "$CONTAINERS" ;;
  inspect) awk -v c="$4" '$1 == c {print $2}' "$CONTAINERS" ;;
  image)
    case "$2" in
      ls) awk '{print $1}' "$IMAGES" ;;
      inspect) line=$(awk -v i="$5" '$1 == i' "$IMAGES"); [ -n "$line" ] || exit 1; echo "$line" ;;
      rm) case "$3" in a_stuck) echo 'conflict: must be forced' >&2; exit 1 ;; esac; echo "Deleted: $3" ;;
    esac ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$root/docker"

cat > "$root/containers" <<'CT'
c1 used
c2 stopped
CT
cat > "$root/images" <<'IMG'
a_stuck 2026-01-01T00:00:00.5Z ghcr.io/x/stuck:1
dangling 2026-01-01T00:00:00.5Z
old 2026-01-01T00:00:00.5Z ghcr.io/x/old:2
rh_ancient 2025-06-01T00:00:00.5Z rollhook.example.com/app:v0 ghcr.io/x/other:1
rh_old 2026-01-01T00:00:00.5Z rollhook.example.com/app:v1
rh_young 2026-01-03T00:00:00.5Z rollhook.example.com/app:v2
stopped 2026-01-01T00:00:00.5Z ghcr.io/x/stopped:1
used 2026-01-01T00:00:00.5Z ghcr.io/x/used:1
young 2026-01-03T00:00:00.5Z ghcr.io/x/young:3
IMG

export CALLS="$root/calls" IMAGES="$root/images" CONTAINERS="$root/containers" DOCKER="$root/docker"
export ROLLHOOK_HOST=rollhook.example.com PRUNE_BEFORE=2026-01-02T00:00:00
run() { # prune-images.sh arguments; output in out, docker calls in calls
  : > "$root/calls"
  bash "$here/prune-images.sh" "$@" >"$root/out" 2>&1
}
bad() { echo "✗ $1" >&2; cat "$root/out" "$root/calls" >&2; fail=1; }
removed() { grep -qxF "docker image rm $1" "$root/calls" || bad "expected removal: $1"; }
kept() { grep -qxF "docker image rm $1" "$root/calls" && bad "must not remove: $1"; return 0; }

run --older-than 48 && bad "a failed removal must exit non-zero"
[ "$(tail -n 1 "$root/out")" = 'prune-images: older than 48 h: removed 2, failed 1, kept 6' ] || bad "no total line"
removed a_stuck; removed dangling; removed old
for id in rh_ancient rh_old rh_young stopped used young; do kept "$id"; done
[ "$(grep -c '^docker image rm' "$root/calls")" = 3 ] || bad "exactly three removals attempted"
grep -q 'image rm sha256\|image rm a_stuck FAILED' "$root/out" || bad "no FAILED line"

unset PRUNE_BEFORE
run --older-than 0 && bad "--older-than 0 with a failed removal must exit non-zero"
[ "$(tail -n 1 "$root/out")" = 'prune-images: older than 0 h: removed 3, failed 1, kept 5' ] || bad "--older-than 0: no total line"
removed young; kept rh_young
export PRUNE_BEFORE=2026-01-02T00:00:00

export FAIL_PS=1
if run --older-than 48; then bad "a failed listing must exit non-zero"; fi
unset FAIL_PS
grep -q 'FAILED to list containers' "$root/out" || bad "no listing FAILED line"
grep -q '^docker image rm' "$root/calls" && bad "a failed listing removed something"

if run --older-than soon; then bad "a bad argument must exit non-zero"; fi
grep -q '^docker image rm' "$root/calls" && bad "a bad argument removed something"

[ "$fail" -eq 0 ] && echo "OK: prune-images"
exit "$fail"
