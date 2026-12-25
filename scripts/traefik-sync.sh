#!/usr/bin/env bash
# Publishes traefik/dynamic to traefik/live, the directory Traefik watches, one atomic rename per file.
# Never point the watcher at a tracked directory: git unlinks a file before it writes the new one, and
# Traefik reloads in between, which drops every middleware of that file from its routers.
set -euo pipefail
shopt -s nullglob
cd "$(dirname "$0")/.."

src=traefik/dynamic
live=traefik/live
files=("$src"/*.yml "$src"/*.yaml "$src"/*.toml)
[ "${#files[@]}" -gt 0 ] || { echo "ERROR: no dynamic config in $src" >&2; exit 1; }
mkdir -p "$live"

for f in "${files[@]}"; do
  to="$live/${f##*/}"
  cmp -s "$f" "$to" && continue
  # Traefik loads only .yml, .yaml and .toml, so the half-written copy is never read.
  cp "$f" "$to.tmp"
  chmod 644 "$to.tmp"
  mv -f "$to.tmp" "$to"
  echo "  ✓ $to"
done

for f in "$live"/*.yml "$live"/*.yaml "$live"/*.toml; do
  [ -f "$src/${f##*/}" ] && continue
  rm -f "$f"
  echo "  ✓ removed $f"
done
