#!/usr/bin/env bash
# Build and push rollhook.jkrumm.com/shutterflow-key-broker:<sha> (shutterflow 0040). The broker
# has no CI deploy; this is its only build path (key-broker-deploy.sh calls it). Ship the source first, from the commit whose sha you pass:
#
#   git -C <shutterflow checkout> archive <sha> | ssh vps 'rm -rf /tmp/shutterflow-bootstrap && mkdir -p /tmp/shutterflow-bootstrap && tar -x -C /tmp/shutterflow-bootstrap'
#
# Run via:  make shutterflow-key-broker-image TAG=<sha>
# Requires: ROLLHOOK_PUSH_TOKEN (a RollHook push-scope token) in env (provided by op run via the Make target).

set -euo pipefail

TAG="${1:?usage: key-broker-image.sh <shutterflow commit sha>}"
: "${ROLLHOOK_PUSH_TOKEN:?ROLLHOOK_PUSH_TOKEN not set — run via 'make shutterflow-key-broker-image'}"

REGISTRY="rollhook.jkrumm.com"
SRC_DIR="${SHUTTERFLOW_SRC_DIR:-/tmp/shutterflow-bootstrap}"
IMAGE="${REGISTRY}/shutterflow-key-broker:${TAG}"

if [ ! -f "${SRC_DIR}/apps/key-broker/Dockerfile" ]; then
  echo "✗ ${SRC_DIR}/apps/key-broker/Dockerfile not found — ship the source first (see the header of this script)"
  exit 1
fi

# Never overwrite the tag a healthy broker serves: a later `up` would swap in the new bytes, and a
# rollback to it would not be the image that was running.
for id in $(docker ps -q --filter label=com.docker.compose.service=shutterflow-key-broker); do
  if [ "$(docker inspect --format '{{.Config.Image}} {{.State.Status}} {{.State.Health.Status}}' "$id")" = "${IMAGE} running healthy" ]; then
    echo "✗ a healthy key broker already runs ${TAG} — not rebuilding its tag"
    exit 1
  fi
done

echo "[1/3] docker login ${REGISTRY}"
echo "${ROLLHOOK_PUSH_TOKEN}" | docker login "${REGISTRY}" -u rollhook --password-stdin

echo "[2/3] Build ${IMAGE}"
docker build --build-arg SERVICE_VERSION="${TAG}" -t "${IMAGE}" -f "${SRC_DIR}/apps/key-broker/Dockerfile" "${SRC_DIR}"

echo "[3/3] Push ${IMAGE}"
docker push "${IMAGE}"

echo "Done. Deploy with:  make shutterflow-key-broker-deploy TAG=${TAG} SRC_DIR=${SRC_DIR}"
