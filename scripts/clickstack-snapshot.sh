#!/usr/bin/env bash
# =============================================================================
# ClickStack volume snapshot and dev restore (docs/clickstack-upgrade.md).
#
#   snapshot                VPS, ENV=prod (make clickstack-snapshot): stop clickstack, tar the Mongo and
#                           ClickHouse volumes into ~/clickstack-snapshots/<UTC>/, start it again. One
#                           complete snapshot is kept.
#   restore-dev <dir>       mini, ENV=dev (make clickstack-rehearse-restore SNAPSHOT=<dir>): save the dev
#                           volumes to ~/clickstack-dev-backup/<UTC>/, then replace them with <dir>'s tars.
#   plan | plan-restore <dir>   print the docker commands of the two modes; change nothing.
#
# The tars stream over stdout/stdin: the mini's Docker VM only mounts listed host paths, so a bind mount of
# a snapshot directory would arrive empty there.
# =============================================================================
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

COMPOSE=(docker compose -f compose.monitoring.yml)
CONTAINER=clickstack
VOLUMES=(clickstack-db clickstack-ch-data)
# The compose project is the checkout's directory name, "vps" on both hosts. The override is for tests.
PREFIX="${CLICKSTACK_VOLUME_PREFIX:-vps_}"
# The marker of the VPS (as in the Makefile). The override is for tests.
VPS_MARKER="${CLICKSTACK_VPS_MARKER:-/etc/vps}"
# Restored alerts have no new data and would fire: every restored webhook points here instead (refused).
MUTED_URL="http://127.0.0.1:9/muted-for-rehearsal"

STOP=("${COMPOSE[@]}" stop "$CONTAINER")
# --no-recreate: a pulled tag bump must not upgrade ClickStack at the end of a snapshot.
START=("${COMPOSE[@]}" up -d --no-recreate --no-deps --wait --wait-timeout 300 "$CONTAINER")

die() {
  echo "ERROR: $*" >&2
  exit 1
}

prod_image() {
  sed -n 's|^ *image: \(clickhouse/clickstack-all-in-one:[^ ]*\).*|\1|p' compose.monitoring.yml
}

tar_out() { # <image> <volume>
  DOCKER_ARGS=(docker run --rm --entrypoint tar -v "${PREFIX}$2:/v:ro" "$1" -cf - -C /v .)
}

tar_in() { # <image> <volume>
  DOCKER_ARGS=(docker run --rm -i --entrypoint tar -v "${PREFIX}$2:/v" "$1" -xf - -C /v)
}

clear_volume() { # <image> <volume>
  DOCKER_ARGS=(docker run --rm --entrypoint sh -v "${PREFIX}$2:/v" "$1" -c 'find /v -mindepth 1 -delete')
}

copy_volume() { # <image> <from volume> <to volume>
  DOCKER_ARGS=(docker run --rm --entrypoint sh -v "${PREFIX}$2:/from:ro" -v "${PREFIX}$3:/to" "$1" -c 'cp -a /from/. /to/')
}

checksum() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$@"; else shasum -a 256 "$@"; fi
}

# Writes TAG and SHA256SUMS; a directory with SHA256SUMS is a complete snapshot.
seal() { # <dir> <tag>
  echo "$2" >"$1/TAG"
  (cd "$1" && checksum "${VOLUMES[@]/%/.tar}" >SHA256SUMS.tmp && mv SHA256SUMS.tmp SHA256SUMS)
}

save_volumes() { # <image> <dir>
  local volume
  for volume in "${VOLUMES[@]}"; do
    echo "tar ${PREFIX}${volume} -> $2/${volume}.tar"
    tar_out "$1" "$volume"
    "${DOCKER_ARGS[@]}" >"$2/${volume}.tar"
  done
}

# ---------------------------------------------------------------------------
# snapshot
# ---------------------------------------------------------------------------
STOPPED=0
NEW_DIR=""

snapshot_cleanup() {
  local rc=$?
  set +e
  trap '' INT TERM HUP PIPE
  if [ "$STOPPED" = 1 ]; then
    echo "starting clickstack again" >&2
    "${START[@]}" || echo "ERROR: clickstack did not come back healthy, check 'docker ps' and 'docker logs clickstack'" >&2
  fi
  if [ -n "$NEW_DIR" ] && [ ! -f "$NEW_DIR/SHA256SUMS" ]; then
    echo "removing the incomplete snapshot $NEW_DIR" >&2
    rm -rf "$NEW_DIR"
  fi
  exit "$rc"
}

snapshot() {
  [ -d "$VPS_MARKER" ] || die "the snapshot mode runs on the VPS only"
  [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = true ] ||
    die "the $CONTAINER container is not running"
  local image root old started=0
  # The running container's image, not the compose file's: it is what wrote the data.
  image=$(docker inspect -f '{{.Config.Image}}' "$CONTAINER")
  root="$HOME/clickstack-snapshots"

  umask 077
  mkdir -p "$root"
  NEW_DIR="$root/$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir "$NEW_DIR"
  trap snapshot_cleanup EXIT
  trap 'exit 130' INT TERM HUP

  STOPPED=1
  "${STOP[@]}"
  save_volumes "$image" "$NEW_DIR"
  # Start before hashing: the checksum needs no downtime.
  if "${START[@]}"; then started=1; fi
  STOPPED=0
  seal "$NEW_DIR" "${image##*:}"
  for old in "$root"/*/; do
    [ "${old%/}" = "$NEW_DIR" ] || rm -rf "${old%/}"
  done
  echo "snapshot complete: $NEW_DIR"
  du -sh "$NEW_DIR"
  [ "$started" = 1 ] || die "the snapshot is complete, but clickstack did not come back healthy"
}

# ---------------------------------------------------------------------------
# restore-dev
# ---------------------------------------------------------------------------
mute_webhooks() { # <image> <volume>
  if [ -n "$PLAN" ]; then
    printf 'point every webhook in %s%s at %s; ' "$PREFIX" "$2" "$MUTED_URL"
    return 0
  fi
  docker run --rm --entrypoint sh -v "${PREFIX}$2:/data/db" "$1" -c "
    set -e
    mongod --dbpath /data/db --bind_ip 127.0.0.1 >/tmp/mongod.log &
    until mongo --quiet --eval 1 >/dev/null 2>&1; do kill -0 \$!; sleep 1; done
    mongo --quiet hyperdx --eval 'var r = db.webhooks.updateMany({}, {\$set: {url: \"$MUTED_URL\"}}); print(\"muted webhooks: \" + r.matchedCount)'
    kill \$!
    wait \$!
  "
}

# Runs DOCKER_ARGS with an optional stdin file, or prints it in plan mode: `make -n` shows the restore's own steps.
step() { # [stdin file]
  if [ -n "$PLAN" ]; then
    printf '%s%s; ' "${DOCKER_ARGS[*]}" "${1:+ < $1}"
  elif [ -n "${1:-}" ]; then
    "${DOCKER_ARGS[@]}" <"$1"
  else
    "${DOCKER_ARGS[@]}"
  fi
}

PLAN=""        # set by plan-restore: print the steps instead of running them
STAGED=""      # set once the scratch volume may exist
DIRTY=""       # set while the dev volumes are half replaced
BACKUP_DIR=""

# Not `|| handler` around the steps: that would switch set -e off inside them.
restore_cleanup() {
  local rc=$?
  set +e
  if [ -n "$STAGED" ]; then
    docker volume rm -f "${PREFIX}$STAGED" >/dev/null ||
      echo "ERROR: remove the volume ${PREFIX}$STAGED by hand, it holds unmuted prod data" >&2
  fi
  [ -z "$DIRTY" ] || echo "ERROR: the dev volumes are half replaced, do not start dev; the old dev data is in $BACKUP_DIR" >&2
  exit "$rc"
}

replace_volumes() { # <image> <snapshot dir>
  local image="$1" snapshot="$2" volume staged=""
  # A dev backup (SOURCE=dev) goes back as it was. Anything else carries prod's webhooks: its Mongo is unpacked
  # and muted in a scratch volume first, so the dev volume never holds a live webhook, however the run ends.
  if [ "$(cat "$snapshot/SOURCE" 2>/dev/null)" != dev ]; then
    staged=clickstack-db-staged
    STAGED="$staged"
    clear_volume "$image" "$staged"
    step
    tar_in "$image" "$staged"
    step "$snapshot/clickstack-db.tar"
    mute_webhooks "$image" "$staged"
  fi

  for volume in "${VOLUMES[@]}"; do
    [ -n "$PLAN" ] || echo "replace ${PREFIX}${volume}"
    DIRTY=1
    clear_volume "$image" "$volume"
    step
    if [ "$volume" = clickstack-db ] && [ -n "$staged" ]; then
      copy_volume "$image" "$staged" "$volume"
      step
    else
      tar_in "$image" "$volume"
      step "$snapshot/${volume}.tar"
    fi
  done
  DIRTY=""
}

restore_dev() { # <snapshot dir>
  local snapshot="$1" image tag volume dev_image backup
  [ ! -d "$VPS_MARKER" ] || die "restore-dev never runs on the VPS"
  [ -f "$snapshot/SHA256SUMS" ] && [ -f "$snapshot/TAG" ] || die "$snapshot is not a complete snapshot (SHA256SUMS, TAG)"
  (cd "$snapshot" && checksum -c SHA256SUMS) || die "checksum mismatch in $snapshot"
  [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" != true ] ||
    die "stop the dev clickstack first: make clickstack-down"
  for volume in "${VOLUMES[@]}"; do
    docker volume inspect "${PREFIX}${volume}" >/dev/null 2>&1 ||
      die "volume ${PREFIX}${volume} does not exist (run make clickstack-up and clickstack-down once)"
    [ -z "$(docker ps -q --filter "volume=${PREFIX}${volume}")" ] || die "a running container uses ${PREFIX}${volume}"
  done
  tag=$(cat "$snapshot/TAG")
  image="clickhouse/clickstack-all-in-one:$tag"
  docker image inspect "$image" >/dev/null 2>&1 || docker pull "$image"

  umask 077
  backup="$HOME/clickstack-dev-backup/$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir -p "$(dirname "$backup")"
  mkdir "$backup"
  dev_image=$(docker inspect -f '{{.Config.Image}}' "$CONTAINER" 2>/dev/null) || dev_image="$image"
  docker image inspect "$dev_image" >/dev/null 2>&1 || dev_image="$image"
  save_volumes "$image" "$backup"
  echo dev >"$backup/SOURCE"
  seal "$backup" "${dev_image##*:}"
  echo "dev volumes saved: $backup"
  BACKUP_DIR="$backup"
  trap restore_cleanup EXIT
  trap 'exit 130' INT TERM HUP

  replace_volumes "$image" "$snapshot"
  echo "restored $snapshot (written by $tag). Start it: CLICKSTACK_TAG=<tag> make clickstack-up"
}

# ---------------------------------------------------------------------------
# plan — the same command arrays, printed on one line for `make -n`
# ---------------------------------------------------------------------------
plan() {
  local image volume
  image=$(prod_image)
  printf '%s; ' "${STOP[*]}"
  for volume in "${VOLUMES[@]}"; do
    tar_out "$image" "$volume"
    printf '%s > ~/clickstack-snapshots/<UTC>/%s.tar; ' "${DOCKER_ARGS[*]}" "$volume"
  done
  printf '%s\n' "${START[*]}"
}

plan_restore() { # <snapshot dir>
  local image
  PLAN=1
  image=$(prod_image)
  [ ! -f "$1/TAG" ] || image="clickhouse/clickstack-all-in-one:$(cat "$1/TAG")"
  printf 'verify %s/SHA256SUMS; save dev volumes to ~/clickstack-dev-backup/<UTC>/; ' "$1"
  replace_volumes "$image" "$1"
  echo
}

case "${1:-}" in
snapshot) snapshot ;;
restore-dev) restore_dev "${2:?usage: $0 restore-dev <snapshot dir>}" ;;
plan) plan ;;
plan-restore) plan_restore "${2:?usage: $0 plan-restore <snapshot dir>}" ;;
*) die "usage: $0 snapshot | restore-dev <dir> | plan | plan-restore <dir>" ;;
esac
