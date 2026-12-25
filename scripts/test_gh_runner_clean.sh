#!/usr/bin/env bash
# gh-runner-clean.sh: an idle superseded toolchain cache goes; the highest version and one written today stay.
# Old bun cache entries and _diag logs go, and the cache stays whole while a Runner.Worker runs.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
tmp="$(cd "$tmp" && pwd -P)"
trap 'kill "${worker:-}" 2>/dev/null || true; rm -rf -- "$tmp"' EXIT

runner="$tmp/runners/repo"
cache="$runner/home/cache/repo/vps-repo"
mkdir -p "$runner/bin.1" "$runner/externals.1" "$cache/1.9.0" "$cache/1.10.0/target" "$cache/1.99.0" "$cache/1.100.0" "$tmp/scratch"
ln -s "$runner/bin.1" "$runner/bin"
ln -s "$runner/externals.1" "$runner/externals"
: >"$cache/1.10.0/target/fresh"
touch -t 202601010000 "$cache/1.9.0" "$cache/1.10.0/target" "$cache/1.10.0" "$cache/1.99.0" "$cache/1.100.0"

# Kept volumes: 2 + 5 + 0.5 GB is over the 6 GiB (6.44 GB) bound, so only the largest goes.
cat >"$tmp/docker" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "volume ls") printf 'small\nbig\ntiny\n' ;;
  "system df") printf 'small 2GB\nbig 5GB\ntiny 500MB\nunlabelled 40GB\n' ;;
  "volume rm")
    [[ "$3" != "${IN_USE:-}" ]] || exit 1
    echo "$3" >>"${0%/*}/removed"
    ;;
esac
STUB
chmod +x "$tmp/docker"

fail() { echo "FAIL: $1" >&2; exit 1; }

# The bun cache beside the runners dir, and a runner's _diag. Ages are set on the entry itself.
bun="$tmp/.bun/install/cache"
ago() { python3 -c 'import os,sys,time;t=time.time()-float(sys.argv[1])*86400;[os.utime(p,(t,t)) for p in sys.argv[2:]]' "$@"; }
old_entries=("$bun/old@1.0.0@@@1" "$bun/@scope/old@1.0.0@@@1" "$bun/@GH@owner-repo@@@1" "$bun/old.npm")
new_entries=("$bun/new@1.0.0@@@1" "$bun/@scope/new@1.0.0@@@1")
mkdir -p "${old_entries[@]:0:3}" "${new_entries[@]}" "$bun/.tmp/stale" "$bun/.tmp/live" "$runner/_diag/pages"
: >"$bun/old.npm"
ago 15 "${old_entries[@]}"
ago 13 "${new_entries[@]}"
ago 2 "$bun/.tmp/stale"
ago 0.5 "$bun/.tmp/live"
: >"$runner/_diag/pages/old.log"; : >"$runner/_diag/new.log"
ago 8 "$runner/_diag/pages/old.log"
ago 6 "$runner/_diag/new.log"

# A stand-in job process: nothing in the cache goes while it runs (default pattern).
mkdir -p "$tmp/fake"
printf '#!/usr/bin/env bash\nsleep 60\n:\n' >"$tmp/fake/Runner.Worker"
chmod +x "$tmp/fake/Runner.Worker"
"$tmp/fake/Runner.Worker" 2>/dev/null & worker=$!
sleep 1
DOCKER="$tmp/docker" RUNNERS_DIR="$tmp/runners" TMP_DIR="$tmp/scratch" SKIP_APT_CLEAN=1 bash "$here/gh-runner-clean.sh" >/dev/null
for p in "${old_entries[@]}" "$bun/.tmp/stale"; do [[ -e "$p" ]] || fail "removed while a job runs: $p"; done
# The stand-in exits by itself once its sleep is gone, so it may be gone before the kill.
pkill -P "$worker" || true; kill "$worker" 2>/dev/null || true; wait "$worker" 2>/dev/null || true
rm "$tmp/removed"

# A pattern nothing matches: CI runs this test inside a real job.
export RUNNER_WORKER_PATTERN="$tmp/no-job"
DOCKER="$tmp/docker" RUNNERS_DIR="$tmp/runners" TMP_DIR="$tmp/scratch" SKIP_APT_CLEAN=1 bash "$here/gh-runner-clean.sh" >/dev/null

for p in "${old_entries[@]}" "$bun/.tmp/stale" "$runner/_diag/pages/old.log"; do [[ ! -e "$p" ]] || fail "old entry kept: $p"; done
for p in "${new_entries[@]}" "$bun/.tmp/live" "$runner/_diag/new.log"; do [[ -e "$p" ]] || fail "fresh entry removed: $p"; done
[[ ! -e "$cache/1.9.0" ]] || fail "idle superseded toolchain cache kept"
[[ ! -e "$cache/1.99.0" ]] || fail "idle superseded toolchain cache kept (version order)"
[[ -d "$cache/1.10.0" ]] || fail "cache written today removed"
[[ -d "$cache/1.100.0" ]] || fail "highest toolchain cache removed"
[[ "$(cat "$tmp/removed")" == big ]] || fail "kept volumes: wrong removal"
rm "$tmp/removed"
! IN_USE=big DOCKER="$tmp/docker" RUNNERS_DIR="$tmp/runners" TMP_DIR="$tmp/scratch" SKIP_APT_CLEAN=1 bash "$here/gh-runner-clean.sh" &>/dev/null || fail "volume in use: exit 0"
[[ "$(cat "$tmp/removed")" == small ]] || fail "volume in use: the next largest stayed"
echo "gh-runner-clean: ok"
