#!/usr/bin/env bash
# gh-runner-clean.sh: an idle superseded toolchain cache goes; the highest version and one written today stay.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
tmp="$(cd "$tmp" && pwd -P)"
trap 'rm -rf -- "$tmp"' EXIT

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

DOCKER="$tmp/docker" RUNNERS_DIR="$tmp/runners" TMP_DIR="$tmp/scratch" SKIP_APT_CLEAN=1 bash "$here/gh-runner-clean.sh" >/dev/null

fail() { echo "FAIL: $1" >&2; exit 1; }
[[ ! -e "$cache/1.9.0" ]] || fail "idle superseded toolchain cache kept"
[[ ! -e "$cache/1.99.0" ]] || fail "idle superseded toolchain cache kept (version order)"
[[ -d "$cache/1.10.0" ]] || fail "cache written today removed"
[[ -d "$cache/1.100.0" ]] || fail "highest toolchain cache removed"
[[ "$(cat "$tmp/removed")" == big ]] || fail "kept volumes: wrong removal"
rm "$tmp/removed"
! IN_USE=big DOCKER="$tmp/docker" RUNNERS_DIR="$tmp/runners" TMP_DIR="$tmp/scratch" SKIP_APT_CLEAN=1 bash "$here/gh-runner-clean.sh" &>/dev/null || fail "volume in use: exit 0"
[[ "$(cat "$tmp/removed")" == small ]] || fail "volume in use: the next largest stayed"
echo "gh-runner-clean: ok"
