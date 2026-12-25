#!/usr/bin/env bash
# =============================================================================
# MariaDB restore from S3 → OVERWRITES the PRODUCTION FPP database.
#
# THIS IS A LAST-RESORT DISASTER-RECOVERY TOOL. There is deliberately NO `make`
# target for it. It is heavily gated (see guard below). Read
# docs/disaster-recovery.md FIRST.
#
# Usage (human, deliberate), on the server: the database is reachable only there.
#   BREAK_GLASS=1 op run --env-file=.env.tpl -- ./apps/fpp/scripts/restore-mariadb.sh
# Required env vars: MARIADB_DB, MARIADB_ROOT_PASSWORD, AWS_*
# =============================================================================
set -euo pipefail

# shellcheck source=scripts/lib-backup.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../../scripts/lib-backup.sh"

BACKUP_PREFIX="backups/vps/mariadb"

log() { echo "[$(date +%H:%M:%S)] $*"; }

log "Listing recent backups in s3://${AWS_S3_BUCKET}/${BACKUP_PREFIX}/ ..."
aws s3 ls "s3://${AWS_S3_BUCKET}/${BACKUP_PREFIX}/" \
  --endpoint-url "${AWS_S3_ENDPOINT}" \
  | sort -r | head -10

echo
read -rp "Enter exact filename to restore (e.g. mariadb_${MARIADB_DB}_20260505_030000.sql.gz): " BACKUP_FILE
[[ -z "${BACKUP_FILE}" ]] && { echo "No filename — abort."; exit 1; }

# ─── PRODUCTION RESTORE GUARD ────────────────────────────────────────────────
# Overwrites PROD. No make target. Human-only. See docs/disaster-recovery.md.
#   1. refuses on passwordless-sudo hosts (the VPS) unless BREAK_GLASS=1
#   2. requires a real sudo password (proves a present human / local machine)
#   3. requires typing the exact database name
echo
echo "##############################################################"
echo "#  DANGER: about to DROP & RESTORE the PRODUCTION database.   #"
echo " Source: s3://${AWS_S3_BUCKET}/${BACKUP_PREFIX}/${BACKUP_FILE}"
echo "##############################################################"
sudo -k 2>/dev/null || true
if [[ "${BREAK_GLASS:-}" != "1" ]] && sudo -n true 2>/dev/null; then
  echo "REFUSED: passwordless sudo detected — this looks like the VPS."
  echo "For genuine DR run it here, on the server (the only place that reaches the"
  echo "database), with BREAK_GLASS=1. See docs/disaster-recovery.md."
  exit 1
fi
echo "Authenticate as a human operator (sudo password required):"
sudo -v
read -rp "Type the database name to confirm: " CONFIRM
[[ "${CONFIRM}" != "${MARIADB_DB}" ]] && { echo "Mismatch — abort."; exit 1; }
# ─────────────────────────────────────────────────────────────────────────────

# Read and checked whole BEFORE the drop: a missing object or a cut dump leaves the database as it is.
TMP=$(mktemp /tmp/mariadb_restore.XXXXXX)
trap 'rm -f "${TMP}"' EXIT
log "Downloading ${BACKUP_FILE} from S3..."
aws s3 cp "s3://${AWS_S3_BUCKET}/${BACKUP_PREFIX}/${BACKUP_FILE}" "${TMP}" \
  --endpoint-url "${AWS_S3_ENDPOINT}"
if ! sql_dump_complete "${TMP}"; then
  log "Dump damaged or incomplete (no '-- Dump completed' trailer): nothing was changed"
  exit 1
fi

# -e NAME without a value: docker reads it from its own environment, so it is not in the process list.
export MYSQL_PWD="${MARIADB_ROOT_PASSWORD}"

log "Dropping and recreating ${MARIADB_DB}..."
docker exec -i \
  -e MYSQL_PWD \
  mariadb mariadb -u root <<SQL
DROP DATABASE IF EXISTS \`${MARIADB_DB}\`;
CREATE DATABASE \`${MARIADB_DB}\`
  CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
SQL

log "Loading ${BACKUP_FILE} → mariadb..."
gzip -dc "${TMP}" \
  | docker exec -i \
      -e MYSQL_PWD \
      mariadb mariadb -u root "${MARIADB_DB}"

log "Restore complete. Run 'make fpp-mariadb-setup' to ensure fpp user grants are intact."
