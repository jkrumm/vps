#!/usr/bin/env bash
# =============================================================================
# Remove unused Docker images older than HOURS on the prod daemon, never RollHook's. Called by
# cron/docker-prune (04:30, 48), scripts/disk-pressure.sh (12) and make prune (0).
#
# An image goes only when no container uses it (running or stopped), it was created before the cutoff,
# and no tag is under RollHook's host (ROLLHOOK_HOST). RollHook keeps its own last five images per app
# on this host (ROLLHOOK_IMAGE_KEEP_COUNT) and rolls back to them, so their age does not count.
# Untagged images stay candidates. `docker image rm` runs without -f: a failed removal is counted and
# the rest still go. A failed listing removes nothing. The last line is the total; the cron logs only it.
#
# Usage: prune-images.sh --older-than <hours>   (cron/docker-prune 04:30 as jkrumm; scripts/disk-pressure.sh as root)
# Env: ROLLHOOK_HOST (rollhook.jkrumm.com). Tests: DOCKER, PRUNE_BEFORE (the cutoff, UTC RFC 3339).
# =============================================================================
set -euo pipefail

ROLLHOOK_HOST="${ROLLHOOK_HOST:-rollhook.jkrumm.com}"
DOCKER="${DOCKER:-docker}"

if [[ $# -ne 2 || "$1" != --older-than || ! "$2" =~ ^[0-9]+$ ]]; then
  echo "usage: prune-images.sh --older-than <hours>" >&2
  exit 2
fi
hours="$2"

cutoff() { # UTC to the second: the first 19 characters of `created` compare as text
  if [[ -n "${PRUNE_BEFORE:-}" ]]; then echo "$PRUNE_BEFORE"; return; fi
  if (( hours == 0 )); then date -u +%Y-%m-%dT%H:%M:%S; return; fi
  date -u -d "-${hours} hours" +%Y-%m-%dT%H:%M:%S
}

used_images() { # the image ID of every container, running or stopped
  local ids id
  ids=$("$DOCKER" ps -aq --no-trunc) || return 1
  while read -r id; do
    [[ -n "$id" ]] || continue
    "$DOCKER" inspect --format '{{.Image}}' "$id" || return 1
  done <<< "$ids"
}

removable() { # image, created, tags: 0 when no container uses it, it is older than the cutoff, and no tag is RollHook's
  local image="$1" created="$2" tags="$3"
  if grep -qxF "$image" <<< "$used"; then return 1; fi
  case " $tags " in *" ${ROLLHOOK_HOST}/"*) return 1 ;; esac
  [[ "${created:0:19}" < "$cutoff_at" ]]
}

cutoff_at=$(cutoff) && [[ -n "$cutoff_at" ]] || { echo "prune-images: FAILED to compute the ${hours} h cutoff" >&2; exit 1; }
used=$(used_images) || { echo "prune-images: FAILED to list containers" >&2; exit 1; }
listed=$("$DOCKER" image ls -q --no-trunc) || { echo "prune-images: FAILED to list images" >&2; exit 1; }

removed=0 failed=0 kept=0
while read -r id; do
  [[ -n "$id" ]] || continue
  info=$("$DOCKER" image inspect --format '{{.Id}} {{.Created}} {{range .RepoTags}}{{.}} {{end}}' "$id") || { kept=$((kept + 1)); continue; }
  read -r image created tags <<< "$info"
  if ! removable "$image" "$created" "$tags"; then
    kept=$((kept + 1))
    continue
  fi
  if "$DOCKER" image rm "$image" >/dev/null 2>&1; then
    removed=$((removed + 1))
  else
    failed=$((failed + 1))
    echo "prune-images: image rm ${image} FAILED" >&2
  fi
done <<< "$(sort -u <<< "$listed")"

echo "prune-images: older than ${hours} h: removed ${removed}, failed ${failed}, kept ${kept}"
(( failed == 0 ))
