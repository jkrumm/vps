#!/usr/bin/env bash
# =============================================================================
# Trim what a self-updating Actions runner leaves behind (cron/docker-prune, daily, root).
#
# Each self-update of a runner (it follows GitHub's latest release, docs/gh-runner.md) keeps the
# previous `bin.<ver>` / `externals.<ver>` beside the current ones and leaves the downloaded
# package in `_work/_update`: ~1.3 GB per runner and update, ~8 GB across the six runners on
# 2026-11-17 (measured, issue_2033). Nothing reads them again — the `bin` and `externals`
# symlinks name the live pair, and a runner that updates fetches a fresh package.
#
# Deletes, per runner under $RUNNERS_DIR:
#   - bin.* / externals.* directories the two symlinks do not point at
#   - _work/_update
# only when untouched for a day, so an update in flight (it writes both) is never cut.
#   - host scratch that nothing bounds (measured 2026-11-20, issue_2637): /tmp/pytest-of-gh-runner
#     (CI test leftovers, 1.1 GB; one per runner in its private /tmp) once untouched for a day, and the apt package cache (1.4 GB, only
#     ever refetched). Factory leads' `~/exp<issue>` scratch is scripts/exp-sweep.sh's (04:45).
# Job work directories are left alone: they are bounded by one checkout per runner and repo
# (actions/checkout replaces it).
#
# Usage: gh-runner-clean.sh   (root, or the gh-runner user)
# =============================================================================
set -euo pipefail

RUNNERS_DIR="${RUNNERS_DIR:-/home/gh-runner/runners}"
TMP_DIR="${TMP_DIR:-/tmp}"
freed=0

remove() {
  local dir="$1" kb
  kb=$(du -sk "$dir" | cut -f1)
  rm -rf "$dir"
  freed=$((freed + kb))
  echo "removed ${dir} ($((kb / 1024)) MB)"
}

shopt -s nullglob
for runner in "$RUNNERS_DIR"/*/; do
  runner="${runner%/}"
  live_bin=$(readlink -f "$runner/bin" 2>/dev/null || true)
  live_ext=$(readlink -f "$runner/externals" 2>/dev/null || true)
  # No symlink = not a layout this script understands: leave the runner alone.
  [[ -n "$live_bin" && -n "$live_ext" ]] || continue

  for dir in "$runner"/bin.* "$runner"/externals.*; do
    [[ -d "$dir" ]] || continue
    [[ "$(readlink -f "$dir")" == "$live_bin" || "$(readlink -f "$dir")" == "$live_ext" ]] && continue
    [[ -z "$(find "$dir" -maxdepth 0 -mtime -1)" ]] || continue
    remove "$dir"
  done

  update="$runner/_work/_update"
  if [[ -d "$update" && -z "$(find "$update" -maxdepth 0 -mtime -1)" ]]; then
    remove "$update"
  fi
done

# Host scratch. A pytest tree untouched for a day belongs to no running job.
# Each runner service has a private /tmp (setup-gh-runner.sh), which only root can enter.
for pytest_dir in "$TMP_DIR/pytest-of-gh-runner" "$TMP_DIR"/systemd-private-*-actions.runner.*/tmp/pytest-of-gh-runner; do
  if [[ -d "$pytest_dir" && -z "$(find "$pytest_dir" -maxdepth 0 -mtime -1)" ]]; then
    remove "$pytest_dir"
  fi
done

# apt's package cache is only ever refetched (root only: it owns /var/cache/apt).
if [[ $EUID -eq 0 && -z "${SKIP_APT_CLEAN:-}" ]] && command -v apt-get >/dev/null; then
  kb=$(du -sk /var/cache/apt | cut -f1)
  apt-get clean
  freed=$((freed + kb - $(du -sk /var/cache/apt | cut -f1)))
  echo "apt cache cleaned"
fi

echo "freed $((freed / 1024)) MB"
