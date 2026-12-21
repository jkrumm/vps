#!/usr/bin/env bash
# Deploy the shutterflow key broker stop-then-start. RollHook cannot: it only rolls (new before
# old), and the broker must never run twice (in-process mint mutex; purges.json is read once at
# boot and rewritten whole). Builds and pushes the image, recreates only the broker, and puts the
# previous image back when the new one does not become healthy.
#
# Run via:  make shutterflow-key-broker-deploy TAG=<sha> SRC_DIR=<shipped source tree>
# Requires: the compose secrets and ROLLHOOK_PUSH_TOKEN in env, SHUTTERFLOW_SHARE_IMAGE pinned
# (both provided by the Make target).

set -euo pipefail

usage="usage: key-broker-deploy.sh <40-char shutterflow sha> <source dir>"
TAG="${1:?$usage}"
SRC_DIR="${2:?$usage}"
[[ "$TAG" =~ ^[0-9a-f]{40}$ ]] || { echo "✗ TAG must be a 40-character commit sha, got '${TAG}'" >&2; exit 1; }

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$(dirname "$SCRIPTS")"
SERVICE="shutterflow-key-broker"
IMAGE="rollhook.jkrumm.com/${SERVICE}:${TAG}"
# The image's healthcheck probes every 30 s and gives up after 3 failures.
WAIT_TIMEOUT=120

containers() {
  docker ps -aq --filter label=com.docker.compose.project=shutterflow --filter "label=com.docker.compose.service=${SERVICE}"
}

# Exactly one broker container, running this image, healthy.
healthy_on() {
  local id state
  id="$(containers)"
  [ -n "$id" ] && [ "$(wc -l <<<"$id")" -eq 1 ] || return 1
  state="$(docker inspect --format '{{.Config.Image}} {{.State.Status}} {{.State.Health.Status}}' "$id")" || return 1
  [ "$state" = "$1 running healthy" ]
}

# Compose stops the old container before it starts the new one.
swap() {
  SHUTTERFLOW_KEY_BROKER_IMAGE="$1" docker compose -f "${APP_DIR}/compose.yml" --env-file "${APP_DIR}/.env" \
    up -d --no-deps --wait --wait-timeout "$WAIT_TIMEOUT" "$SERVICE" && healthy_on "$1"
}

# Also keeps a rebuild from overwriting the tag that is serving.
if healthy_on "$IMAGE"; then
  echo "✓ ${SERVICE} already runs ${TAG} and is healthy"
  exit 0
fi

previous=""
current="$(containers | head -1)"
if [ -n "$current" ]; then
  previous="$(docker inspect --format '{{.Config.Image}}' "$current")"
fi

# A failed build or push exits here with the running broker untouched.
SHUTTERFLOW_SRC_DIR="$SRC_DIR" "${SCRIPTS}/key-broker-image.sh" "$TAG"

echo "Replacing ${previous:-no container} with ${IMAGE}"
if swap "$IMAGE"; then
  echo "✓ ${SERVICE} runs ${TAG} and is healthy"
  exit 0
fi

echo "✗ ${TAG} did not become healthy" >&2
for id in $(containers); do docker logs --tail 30 "$id" >&2 || true; done

if [ -z "$previous" ] || [ "$previous" = "$IMAGE" ]; then
  echo "✗ no other image to go back to — ${SERVICE} needs a manual fix" >&2
  exit 1
fi

echo "Putting ${previous} back" >&2
if swap "$previous"; then
  echo "✗ deploy failed; ${previous} is running and healthy again" >&2
else
  echo "✗ deploy failed AND ${previous} did not come back healthy — ${SERVICE} needs a manual fix" >&2
fi
exit 1
