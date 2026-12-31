#!/usr/bin/env bash
# =============================================================================
# Daytime copy of the software factory's schema to the HomeLab. Dev-host only. The
# nightly backup (backup-pg-dev.sh) is one a day; a disk lost in the evening would
# cost the day's Issues, decisions and plans. This dumps schema `factory` of database
# `shared` without the rows of factory.test_results (most of its size, needed by
# nobody after a loss). Scheduled every four hours by day by the
# com.jkrumm.vps-factory-dump LaunchAgent (launchd/, installed by
# `make dev-pg-launchd`) through `jobrun`.
#
# One file per run, <dest>/factory-4h/<UTC timestamp>.dump (pg_dump custom format).
# Uploaded as .dump.partial and renamed only when its sha256 matches. The newest 12
# are kept. A folder of its own: the nightly retention, the restore drill and the
# offsite check match timestamp names directly under <dest>.
# Restoring: docs/disaster-recovery.md.
#
# Env (optional): PG_DEV_BACKUP_DEST as in backup-pg-dev.sh.
# =============================================================================
set -euo pipefail
umask 077

DEST="${PG_DEV_BACKUP_DEST:-homelab:/mnt/hdd/backups/vps-mini-postgres}"
DEST_HOST="${DEST%%:*}"
DEST_PATH="${DEST#*:}"
FOLDER="${DEST_PATH}/factory-4h"
KEEP=12
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=30)
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-pg-dev.sh
source "${HERE}/lib-pg-dev.sh"

log() { echo "[$(date +%H:%M:%S)] $*"; }

[[ "${DEST_PATH}" == /* && "${DEST_PATH}" != "/" ]] || { echo "ERROR: PG_DEV_BACKUP_DEST needs an absolute path, got '${DEST}'"; exit 1; }
pg_select_target || exit 1

NAME="$(date -u +%Y%m%dT%H%M%SZ).dump"
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/factory-dump.XXXXXX")
trap 'rm -rf "${STAGE}"' EXIT
FILE="${STAGE}/${NAME}"

log "dump of schema factory (database shared), without the rows of factory.test_results"
pg_exec pg_dump -d shared -n factory --exclude-table-data=factory.test_results --format=custom --compress=6 > "${FILE}"
pg_exec pg_restore --list "${FILE}" > /dev/null
SUM=$(shasum -a 256 "${FILE}" | cut -d' ' -f1)

# Every step returns explicitly: set -e does not reach into a function called as "upload && break".
upload() {
  "${SSH[@]}" "${DEST_HOST}" "umask 077 && mkdir -p '${FOLDER}' && cat > '${FOLDER}/${NAME}.partial'" < "${FILE}" || return 1
  # A retry of an upload that already landed finds the final name and succeeds.
  "${SSH[@]}" "${DEST_HOST}" "cd '${FOLDER}' && f='${NAME}.partial' && { [ -f \"\$f\" ] || f='${NAME}'; } && [ \"\$(sha256sum < \"\$f\" | cut -d' ' -f1)\" = '${SUM}' ] && { [ \"\$f\" = '${NAME}' ] || mv \"\$f\" '${NAME}'; }" || return 1
}
log "upload → ${DEST_HOST}:${FOLDER}/${NAME}"
for attempt in 1 2 3; do
  upload && break
  [[ ${attempt} -lt 3 ]] || { echo "ERROR: upload to ${DEST_HOST} failed after 3 attempts"; exit 1; }
  log "upload attempt ${attempt} failed; retrying in 120s"
  sleep 120
done

# Only timestamp names in this folder can be selected. Partials of failed runs go after a day.
"${SSH[@]}" "${DEST_HOST}" "cd '${FOLDER}' \
  && ls -1 | { grep -E '^[0-9]{8}T[0-9]{6}Z\.dump\$' || true; } | sort -r | tail -n +$((KEEP + 1)) | while IFS= read -r f; do rm -f -- \"\$f\"; done \
  && find . -maxdepth 1 -name '*Z.dump.partial' -mmin +1440 -exec rm -f -- {} +"
log "done: $(du -h "${FILE}" | cut -f1 | tr -d ' '), newest ${KEEP} kept"
