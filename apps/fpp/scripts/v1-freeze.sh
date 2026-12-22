#!/usr/bin/env bash
# =============================================================================
# Stop and restore v1's writes for the cutover. `make fpp-v1-freeze` / `make fpp-v1-thaw CONFIRM=yes`.
#
# freeze  marker → read_only=1 (option file in the mariadb container, so a restart keeps it) →
#         stop v1's server, whose open sockets would let a team play on while its rounds are lost.
# thaw    read_only=0 → one write as v1's user → start the containers freeze stopped.
#
# read_only refuses every user without READ ONLY ADMIN: v1's `fpp` (rights on its own schema) is
# refused, root keeps writing, mariadb-dump and `FLUSH SSL` work.
# The option file lives in the container, so recreating mariadb loses it. The marker makes the
# Makefile refuse or skip every path that recreates it or starts fpp-server: fpp-up and deploy leave
# both alone, fpp-down and fpp-mariadb-upgrade refuse, prune keeps the stopped server, verify skips it.
# The server stays stopped and startable for the 14 days after the cutover.
# RollHook is outside these guards: it falls back to a stopped container, so a push to the branch v1
# would start fpp-server again. Push nothing there while frozen.
# Root credentials are read inside the container. thaw needs MARIADB_FPP_PASSWORD.
# =============================================================================
set -euo pipefail

MODE="${1:-}"
[[ "${MODE}" == freeze || "${MODE}" == thaw ]] || { echo "usage: v1-freeze.sh freeze|thaw"; exit 2; }
[[ "${CONFIRM:-}" == yes ]] \
  || { echo "refusing: this ${MODE}s v1's writes on production. Re-run with CONFIRM=yes"; exit 1; }

DB_CONTAINER="${MARIADB_CONTAINER:-mariadb}"
SERVER_SERVICE="${V1_SERVER_SERVICE:-fpp-server}"
# Names of the server containers freeze stopped; present = frozen. Gitignored.
MARKER="${V1_FREEZE_MARKER:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.v1-frozen}"
CNF=/etc/mysql/conf.d/zz-v1-freeze.cnf

log() { echo "[$(date +%H:%M:%S)] $*"; }
die() { echo "ERROR: $*"; exit 1; }

# The single quotes keep this shell out of the container's credentials.
# shellcheck disable=SC2016
sql() {
  docker exec "${DB_CONTAINER}" \
    sh -c 'MYSQL_PWD="$MARIADB_ROOT_PASSWORD" exec mariadb -u root -N -B "$MARIADB_DATABASE" -e "$1"' sh "$1"
}

counts() {
  local tables t n
  tables=$(sql "SELECT table_name FROM information_schema.tables
    WHERE table_schema = DATABASE() AND table_type = 'BASE TABLE' ORDER BY table_name")
  log "Row counts $1:"
  for t in ${tables}; do
    n=$(sql "SELECT COUNT(*) FROM \`${t}\`")
    echo "  ${t}|${n}"
  done
}

[[ "$(docker inspect -f '{{.State.Running}}' "${DB_CONTAINER}" 2>/dev/null)" == true ]] \
  || die "${DB_CONTAINER} is not running"

freeze() {
  counts "before the freeze"

  # The marker first: a deploy that lands in between already leaves mariadb and the server alone.
  touch "${MARKER}"
  # shellcheck disable=SC2016
  docker exec "${DB_CONTAINER}" sh -c 'printf "[mariadbd]\nread_only=ON\n" > "$1" && chmod 644 "$1"' sh "${CNF}"
  grep -qx -- '--read_only=ON' <<<"$(docker exec "${DB_CONTAINER}" my_print_defaults --mysqld)" \
    || die "${CNF} is not read by mariadbd: a restart would lift the freeze"
  sql "SET GLOBAL read_only = ON"
  [[ "$(sql 'SELECT @@global.read_only')" == 1 ]] || die "read_only is not set"
  log "MariaDB is read-only"

  local name running
  running=$(docker ps --filter "label=com.docker.compose.service=${SERVER_SERVICE}" --format '{{.Names}}')
  for name in ${running}; do
    grep -qxF "${name}" "${MARKER}" || echo "${name}" >> "${MARKER}"
    log "Stopping ${name}"
    docker stop "${name}" >/dev/null
  done
  [[ -z "$(docker ps -q --filter "label=com.docker.compose.service=${SERVER_SERVICE}")" ]] \
    || die "a ${SERVER_SERVICE} container is still running"
  log "${SERVER_SERVICE} is stopped"

  counts "after the freeze"
  log "v1 is frozen. Undo: make fpp-v1-thaw CONFIRM=yes"
}

thaw() {
  : "${MARIADB_FPP_PASSWORD:?MARIADB_FPP_PASSWORD unset — run it through make fpp-v1-thaw}"

  docker exec "${DB_CONTAINER}" rm -f "${CNF}"
  sql "SET GLOBAL read_only = OFF"
  [[ "$(sql 'SELECT @@global.read_only')" == 0 ]] || die "read_only is still set"

  # As v1's user over TCP with TLS, the way Vercel writes. A real table: read_only lets temporary ones pass.
  # shellcheck disable=SC2016
  MYSQL_PWD="${MARIADB_FPP_PASSWORD}" docker exec -e MYSQL_PWD "${DB_CONTAINER}" sh -c '
    exec mariadb --protocol=tcp -h 127.0.0.1 --ssl --ssl-verify-server-cert=0 -u fpp "$MARIADB_DATABASE" -e "
      CREATE OR REPLACE TABLE _v1_thaw_probe (n INT);
      INSERT INTO _v1_thaw_probe VALUES (1);
      DROP TABLE _v1_thaw_probe;"' \
    || die "the write as fpp failed: v1 is not writable"
  log "MariaDB takes writes from fpp again"

  local name state
  if [[ -s "${MARKER}" ]]; then
    while read -r name; do
      log "Starting ${name}"
      docker start "${name}" >/dev/null </dev/null \
        || die "cannot start ${name}. If it is gone: rm ${MARKER} && make fpp-up"
      for _ in $(seq 1 24); do
        state=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${name}" </dev/null)
        [[ "${state}" == healthy || "${state}" == running ]] && break
        sleep 5
      done
      [[ "${state}" == healthy || "${state}" == running ]] || die "${name} is ${state} 120 s after the start"
      log "${name} is ${state}"
    done < "${MARKER}"
  else
    log "freeze stopped no ${SERVER_SERVICE} container: nothing to start"
  fi

  rm -f "${MARKER}"
  counts "after the thaw"
  log "v1 is thawed."
}

"${MODE}"
