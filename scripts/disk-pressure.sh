#!/usr/bin/env bash
# =============================================================================
# Reclaim rebuildable Docker data during the day, only when / is filling up (cron/docker-prune,
# every 15 min, root).
#
# The daily prune (04:30-04:45) bounds what a night leaves, not what a day adds: on 2026-11-30 the
# disk went from 69 % after the prune to 88 % by 21:00 (+9 GiB prod images and cache, +8 GiB runners'
# Docker) and paged at 85 % (issue_3897). At PRESSURE_PCT or over (below the 85 % HyperDX alert;
# disk-watch already pushes at 80 %), this drops only what can be pulled or rebuilt:
#   - prod daemon: build cache down to 3 GB; unused images created over 12 h ago, except RollHook's
#     (tagged under its host, kept at any age: scripts/prune-images.sh, so a rollback finds its tags)
#   - runners' daemon: containers created over STALE_HOURS ago (a job's default limit is 6 h; two
#     hung test containers lived 13 days and pinned a 4.6 GB volume), build cache down to 3 GB.
#     Its images and volumes stay for the 04:35 run: a job in flight may be about to use them.
#     A buildx builder (buildx_buildkit_*) is long-lived by design and stays.
# Never a prod volume or a prod container. Silent below the line.
#
# Usage: disk-pressure.sh   (root)
# Env: PRESSURE_PCT (82), STALE_HOURS (24). Tests: USED_PCT, STALE_BEFORE, DOCKER, RUNNER_DOCKER, PRUNE_IMAGES.
# =============================================================================
set -euo pipefail

PRESSURE_PCT="${PRESSURE_PCT:-82}"
STALE_HOURS="${STALE_HOURS:-24}"
DOCKER="${DOCKER:-docker}"
PRUNE_IMAGES="${PRUNE_IMAGES:-$(cd "$(dirname "$0")" && pwd)/prune-images.sh}"

used_pct() { # the same figure df and disk-watch print
  if [[ -n "${USED_PCT:-}" ]]; then echo "$USED_PCT"; return; fi
  df --output=pcent / | tail -n 1 | tr -dc '0-9'
}

runner_docker() { # the gh-runner user's rootless daemon (docs/gh-runner.md)
  if [[ -n "${RUNNER_DOCKER:-}" ]]; then "$RUNNER_DOCKER" "$@"; return; fi
  local uid
  uid=$(id -u gh-runner)
  runuser -u gh-runner -- env HOME=/home/gh-runner "DOCKER_HOST=unix:///run/user/${uid}/docker.sock" docker "$@"
}

has_runner_daemon() { [[ -n "${RUNNER_DOCKER:-}" ]] || id -u gh-runner >/dev/null 2>&1; }

failed=0
step() { # label, command...; logs the command's last line, a failure does not stop the next step
  local label="$1" out
  shift
  if out=$("$@" 2>&1); then
    echo "${label}: $(tail -n 1 <<<"$out")"
  else
    echo "${label}: FAILED $(tail -n 1 <<<"$out")"
    failed=1
  fi
}

reap_stale_runner_containers() {
  local cutoff ids id created name
  cutoff="${STALE_BEFORE:-$(date -u -d "-${STALE_HOURS} hours" +%Y-%m-%dT%H:%M:%S)}"
  ids=$(runner_docker ps -aq) || { echo "runners containers: FAILED to list"; failed=1; return; }
  for id in $ids; do
    # gone since the list (a job ended): nothing to do
    read -r created name < <(runner_docker inspect --format '{{.Created}} {{.Name}}' "$id" 2>/dev/null) || continue
    name="${name#/}"
    [[ "$name" == buildx_buildkit_* ]] && continue
    # both UTC RFC 3339, so the first 19 characters compare as text
    [[ "${created:0:19}" < "$cutoff" ]] || continue
    step "runners removed container ${name} (created ${created:0:19}Z)" runner_docker rm -f "$id"
  done
}

before=$(used_pct)
(( before >= PRESSURE_PCT )) || exit 0
# the runners' CLI cannot start from root's home
cd /tmp

echo "=== $(date -u +%Y-%m-%dT%H:%M:%SZ) / at ${before}% (line ${PRESSURE_PCT}%)"
step "prod build cache" "$DOCKER" builder prune -af --max-used-space 3GB
step "prod images" "$PRUNE_IMAGES" --older-than 12
if has_runner_daemon; then
  reap_stale_runner_containers
  step "runners build cache" runner_docker builder prune -af --max-used-space 3GB
fi
echo "disk-pressure: / ${before}% -> $(used_pct)%"
exit "$failed"
