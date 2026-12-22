#!/usr/bin/env bash
# gh-runner-clean.sh: a superseded toolchain cache goes, the live one and a day-young one stay.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
tmp="$(cd "$tmp" && pwd -P)"
trap 'rm -rf -- "$tmp"' EXIT

runner="$tmp/runners/repo"
cache="$runner/home/cache/repo/vps-repo"
mkdir -p "$runner/bin.1" "$runner/externals.1" "$cache/1.0.0" "$cache/1.1.0" "$cache/1.2.0" "$tmp/scratch"
ln -s "$runner/bin.1" "$runner/bin"
ln -s "$runner/externals.1" "$runner/externals"
touch -t 202601010000 "$cache/1.0.0"
touch -t 202602010000 "$cache/1.2.0"

RUNNERS_DIR="$tmp/runners" TMP_DIR="$tmp/scratch" SKIP_APT_CLEAN=1 bash "$here/gh-runner-clean.sh" >/dev/null

fail() { echo "FAIL: $1" >&2; exit 1; }
[[ ! -e "$cache/1.0.0" ]] || fail "superseded toolchain cache kept"
[[ ! -e "$cache/1.2.0" ]] || fail "older superseded toolchain cache kept"
[[ -d "$cache/1.1.0" ]] || fail "live toolchain cache removed"
echo "gh-runner-clean: ok"
