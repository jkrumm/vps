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
# Deletes, per runner under $RUNNERS_DIR, as the runner user (RUNNER_USER, gh-runner):
#   - bin.* / externals.* directories the two symlinks do not point at
#   - _work/_update
# only when untouched for a day, so an update in flight (it writes both) is never cut.
# Every path under the runner home is writable by that user, so a job can put a symlink in any
# component; running this part as the owner means a symlink can only lead to what the job could
# already delete. Root never walks these paths.
#
# Deletes, as root, host scratch that only root can reach:
#   - /tmp/pytest-of-gh-runner and each runner service's private /tmp (CI test leftovers, 1.1 GB;
#     setup-gh-runner.sh gives every runner a private /tmp, root-owned above the job's tree),
#     once untouched for a day. Each path must be a real directory at its canonical path: a job
#     can replace the final name with a symlink, and root must not follow it.
#   - the apt package cache (1.4 GB, only ever refetched; apt-get clean needs root).
# Factory leads' `~/exp<issue>` scratch is scripts/exp-sweep.sh's (04:45).
# Job work directories are left alone: they are bounded by one checkout per runner and repo
# (actions/checkout replaces it).
#
# Usage: gh-runner-clean.sh   (root from cron, or the runner user directly)
# =============================================================================
set -euo pipefail
shopt -s nullglob

RUNNERS_DIR="${RUNNERS_DIR:-/home/gh-runner/runners}"
RUNNER_USER="${RUNNER_USER:-gh-runner}"
TMP_DIR="${TMP_DIR:-/tmp}"
freed=0

remove() {
  local dir="$1" kb
  kb=$(du -sk "$dir" | cut -f1)
  rm -rf -- "$dir"
  freed=$((freed + kb))
  echo "removed ${dir} ($((kb / 1024)) MB)"
}

# Runs as the runner user: removes only what that user can already delete.
sweep_runner_home() {
  local runner live_bin live_ext dir update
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
  echo "runner home: freed $((freed / 1024)) MB"
}

# Root only: the runners' private /tmp lives under root-owned directories, and the apt cache is root's.
sweep_root_owned() {
  local pytest_dir
  for pytest_dir in "$TMP_DIR/pytest-of-gh-runner" "$TMP_DIR"/systemd-private-*-actions.runner.*/tmp/pytest-of-gh-runner; do
    [[ -d "$pytest_dir" ]] || continue
    # A symlink anywhere in the path, or at its end, resolves elsewhere: never delete through it.
    [[ "$(readlink -f "$pytest_dir")" == "$pytest_dir" ]] || continue
    [[ -z "$(find "$pytest_dir" -maxdepth 0 -mtime -1)" ]] || continue
    remove "$pytest_dir"
  done

  if [[ $EUID -eq 0 && -z "${SKIP_APT_CLEAN:-}" ]] && command -v apt-get >/dev/null; then
    kb=$(du -sk /var/cache/apt | cut -f1)
    apt-get clean
    freed=$((freed + kb - $(du -sk /var/cache/apt | cut -f1)))
    echo "apt cache cleaned"
  fi
  echo "host scratch: freed $((freed / 1024)) MB"
}

case "${1:-}" in
  --runner-home)
    # Internal: the root run below pipes this script into bash as the runner user.
    sweep_runner_home
    ;;
  "")
    if [[ $EUID -eq 0 ]]; then
      setpriv --reuid="$(id -u "$RUNNER_USER")" --regid="$(id -g "$RUNNER_USER")" --clear-groups \
        env RUNNERS_DIR="$RUNNERS_DIR" bash -s -- --runner-home < "$0"
    else
      sweep_runner_home
    fi
    sweep_root_owned
    ;;
  *)
    echo "usage: $0" >&2
    exit 2
    ;;
esac
