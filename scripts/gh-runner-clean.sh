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
#   - the build caches of a superseded toolchain (`home/cache/<repo>/<runner>/<toolchain>`, weatherorb's
#     cargo target, ~10 GiB each): every toolchain directory but the highest version per runner, once
#     nothing anywhere inside it changed for a day (a nested write does not touch the directory itself)
# only when untouched for a day, so an update in flight (it writes both) is never cut.
# Also per runner: _diag log files older than 7 days (about 230 MB on a busy runner).
# And the runners' shared bun cache (BUN_CACHE_DIR, issue_10208), only while no Runner.Worker process
# runs: entries not changed for 14 days (an entry directory's own mtime is its extraction time; the files
# inside keep the tarball's), and .tmp leftovers older than a day.
# Every path under the runner home is writable by that user, so a job can put a symlink in any
# component; running this part as the owner means a symlink can only lead to what the job could
# already delete. Root never walks these paths.
#
# Then, as the runner user against its rootless daemon: volumes labelled vps.prune.keep survive the 04:35
# volume prune; while they total over KEEP_VOLUMES_MAX_GIB (6) the largest goes, so the label cannot
# outgrow the disk budget (docs/disk.md row runner-docker).
#
# Deletes, as root, host scratch that only root can reach:
#   - /tmp/pytest-of-gh-runner and each runner service's private /tmp (CI test leftovers, 1.1 GB;
#     setup-gh-runner.sh gives every runner a private /tmp, root-owned above the job's tree),
#     once untouched for a day. Each path must be a real directory at its canonical path: a job
#     can replace the final name with a symlink, and root must not follow it.
#   - the apt package cache (1.4 GB, only ever refetched; apt-get clean needs root).
# Factory leads' `~/exp<issue>` scratch is scripts/exp-sweep.sh's (04:45).
# Job work directories and the live toolchain's cache are left alone: they are bounded by one checkout
# per runner and repo (actions/checkout replaces it) and the repo's own cache limit.
#
# Usage: gh-runner-clean.sh   (root from cron, or the runner user directly)
# =============================================================================
set -euo pipefail
shopt -s nullglob

RUNNERS_DIR="${RUNNERS_DIR:-/home/gh-runner/runners}"
RUNNER_USER="${RUNNER_USER:-gh-runner}"  # the user setup-gh-runner.sh creates; keep the two in step
TMP_DIR="${TMP_DIR:-/tmp}"
DOCKER="${DOCKER:-docker}"
BUN_CACHE_DIR="${BUN_CACHE_DIR:-${RUNNERS_DIR%/*}/.bun/install/cache}"  # every job HOME links its .bun/install here
# The process a runner starts per job; the test overrides it, since CI runs the test inside a job.
RUNNER_WORKER_PATTERN="${RUNNER_WORKER_PATTERN:-/Runner\.Worker( |\$)}"
KEEP_VOLUMES_MAX_GIB="${KEEP_VOLUMES_MAX_GIB:-6}"
freed=0
failed=0

# A failed rm is reported and counted; the sweep goes on, so one stuck entry cannot stop the rest.
remove() {
  local dir="$1" kb
  kb=$(du -sk "$dir" 2>/dev/null | cut -f1) || true
  if ! rm -rf -- "$dir"; then
    echo "could not remove ${dir}" >&2
    failed=1
    return 0
  fi
  kb=${kb:-0}
  freed=$((freed + kb))
  echo "removed ${dir} ($((kb / 1024)) MB)"
}

# Runs as the runner user. One line for the whole cache: it holds thousands of entries.
sweep_bun_cache() {
  local cache="$BUN_CACHE_DIR" scope busy=0 before after
  [[ -d "$cache" ]] || return 0
  # Only pgrep's "no match" (1) clears the way: a match or a pgrep that fails leaves the cache.
  pgrep -f "$RUNNER_WORKER_PATTERN" >/dev/null || busy=$?
  if [[ $busy -ne 1 ]]; then
    echo "bun cache: left alone, a runner job is running (pgrep exit ${busy})"
    return 0
  fi
  before=$(du -sk "$cache" 2>/dev/null | cut -f1) || true
  # An @scope directory holds entries one level down; "@GH@owner-repo-…" and the like are entries.
  {
    find "$cache" -mindepth 1 -maxdepth 1 ! -name .tmp \( ! -name '@*' -o -name '@*@*' \) -mmin +$((14 * 24 * 60)) -print0
    for scope in "$cache"/@*/; do
      scope="${scope%/}"
      [[ "${scope##*/}" != @*@* && ! -L "$scope" ]] || continue
      find "$scope" -mindepth 1 -maxdepth 1 -mmin +$((14 * 24 * 60)) -print0
    done
    if [[ -d "$cache/.tmp" && ! -L "$cache/.tmp" ]]; then
      find "$cache/.tmp" -mindepth 1 -maxdepth 1 -mmin +$((24 * 60)) -print0
    fi
  } | xargs -0 rm -rf -- || { echo "could not remove all old bun cache entries" >&2; failed=1; }
  after=$(du -sk "$cache" 2>/dev/null | cut -f1) || true
  freed=$((freed + ${before:-0} - ${after:-0}))
  echo "bun cache: freed $(((${before:-0} - ${after:-0}) / 1024)) MB"
}

# Runs as the runner user: removes only what that user can already delete.
sweep_runner_home() {
  local runner live_bin live_ext dir update runner_cache highest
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

    if [[ -d "$runner/_diag" ]]; then
      find "$runner/_diag" -type f -mmin +$((7 * 24 * 60)) -delete || failed=1
    fi

    # Toolchain directories are version names. The highest is the current one, however long CI was idle;
    # a lower one survives while anything inside it was written in the last day.
    for runner_cache in "$runner"/home/cache/*/*/; do
      highest=$(for dir in "$runner_cache"*/; do basename "$dir"; done | sort -V | tail -n 1)
      for dir in "$runner_cache"*/; do
        dir="${dir%/}"
        [[ "${dir##*/}" != "$highest" ]] || continue
        [[ -z "$(find "$dir" -mtime -1 -print -quit)" ]] || continue
        remove "$dir"
      done
    done
  done
  sweep_bun_cache
  echo "runner home: freed $((freed / 1024)) MB"
}

# Runs as the runner user. Sizes come from `system df -v` ("3.062GB", decimal units).
sweep_kept_volumes() {
  local kept sizes ranked name bytes total=0 max
  kept=$("$DOCKER" volume ls -q --filter label=vps.prune.keep) || return 1
  [[ -n "$kept" ]] || return 0
  sizes=$("$DOCKER" system df -v --format '{{range .Volumes}}{{.Name}} {{.Size}}{{println}}{{end}}') || return 1
  # "<bytes> <name>" per kept volume, largest first.
  ranked=$(awk '
    NR == FNR { keep[$1] = 1; next }
    $1 in keep {
      unit = $2; sub(/^[0-9.]+/, "", unit)
      f = unit == "TB" ? 1e12 : unit == "GB" ? 1e9 : unit == "MB" ? 1e6 : unit == "kB" ? 1e3 : 1
      printf "%.0f %s\n", $2 * f, $1
    }' <(echo "$kept") <(echo "$sizes") | sort -rn)
  while read -r bytes name; do total=$((total + ${bytes:-0})); done <<<"$ranked"
  max=$((KEEP_VOLUMES_MAX_GIB * 1024 * 1024 * 1024))
  # A volume a running job holds cannot go: the next largest does, so the bound still holds.
  while read -r bytes name; do
    ((total > max)) || break
    if "$DOCKER" volume rm "$name" >/dev/null; then
      total=$((total - bytes))
      echo "removed kept volume ${name} (kept volumes over ${KEEP_VOLUMES_MAX_GIB} GiB)"
    else
      echo "could not remove volume ${name}" >&2
      failed=1
    fi
  done <<<"$ranked"
}

# Root only: the runners' private /tmp lives under root-owned directories, and the apt cache is root's.
sweep_root_owned() {
  local pytest_dir unit
  local -a candidates=("$TMP_DIR/pytest-of-gh-runner")
  for unit in "$TMP_DIR"/systemd-private-*-actions.runner.*; do
    # Only root-owned units: a job can make look-alikes in the shared /tmp, but cannot rename
    # entries in a root-owned unit directory, which is where its private /tmp is bound from.
    [[ -n "$(find "$unit" -maxdepth 0 -type d -user root)" ]] || continue
    candidates+=("$unit/tmp/pytest-of-gh-runner")
  done
  for pytest_dir in "${candidates[@]}"; do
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
    exit "$failed"
    ;;
  --kept-volumes)
    # Internal, as --runner-home; DOCKER_HOST names the rootless daemon.
    cd /tmp
    sweep_kept_volumes || failed=1
    exit "$failed"
    ;;
  "")
    if [[ $EUID -eq 0 ]]; then
      # The runner user cannot enter cron's /root: find fails to return there, and -exec deletes nothing.
      script=$(readlink -f "$0")
      cd /
      setpriv --reuid="$(id -u "$RUNNER_USER")" --regid="$(id -g "$RUNNER_USER")" --clear-groups \
        env RUNNERS_DIR="$RUNNERS_DIR" bash -s -- --runner-home < "$script" || failed=1
      sock="/run/user/$(id -u "$RUNNER_USER")/docker.sock"
      if [[ -S "$sock" ]]; then
        setpriv --reuid="$(id -u "$RUNNER_USER")" --regid="$(id -g "$RUNNER_USER")" --clear-groups \
          env HOME="/home/$RUNNER_USER" DOCKER_HOST="unix://$sock" KEEP_VOLUMES_MAX_GIB="$KEEP_VOLUMES_MAX_GIB" \
          bash -s -- --kept-volumes < "$script" || failed=1
      fi
    else
      sweep_runner_home
      sweep_kept_volumes || failed=1
    fi
    sweep_root_owned
    exit "$failed"
    ;;
  *)
    echo "usage: $0" >&2
    exit 2
    ;;
esac
