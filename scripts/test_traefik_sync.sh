#!/usr/bin/env bash
# Runs scripts/traefik-sync.sh on a throwaway tree.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/scripts" "$tmp/traefik/dynamic"
cp "$here/traefik-sync.sh" "$tmp/scripts/"
fail=0

expect() { # label command...
  label=$1; shift
  "$@" || { echo "✗ $label" >&2; fail=1; }
}
sync() { bash "$tmp/scripts/traefik-sync.sh" >"$tmp/out" 2>&1; }
inode() { stat -c %i "$1" 2>/dev/null || stat -f %i "$1"; }
src="$tmp/traefik/dynamic"
live="$tmp/traefik/live"

echo one > "$src/a.yml"
echo two > "$src/b.yml"
expect "first sync" sync
expect "copies" cmp -s "$src/a.yml" "$live/a.yml"

dir=$(inode "$live")
file=$(inode "$live/a.yml")
expect "second sync" sync
expect "unchanged file stays" [ "$(inode "$live/a.yml")" = "$file" ]

echo three > "$src/a.yml"
rm "$src/b.yml"
expect "third sync" sync
expect "updates" cmp -s "$src/a.yml" "$live/a.yml"
expect "replaced, not rewritten" [ "$(inode "$live/a.yml")" != "$file" ]
expect "removes" [ ! -e "$live/b.yml" ]
expect "keeps the mounted directory" [ "$(inode "$live")" = "$dir" ]
expect "leaves no temp file" [ "$(ls -A "$live")" = a.yml ]

rm "$src/a.yml"
if sync; then echo "✗ an empty source must fail" >&2; fail=1; fi
expect "keeps the live config" [ -f "$live/a.yml" ]

[ "$fail" -eq 0 ] && echo "OK: traefik sync"
exit "$fail"
