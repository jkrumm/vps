#!/bin/bash
# PID 1 of ClickStack (compose entrypoint). The image's /etc/local/entry.sh handles no SIGTERM, and PID 1 ignores a
# signal it does not handle: every stop ended in SIGKILL after the grace period, while the collector still accepted
# telemetry into its in-memory batch. Stops in order instead: the collector (closes its receivers, writes what it
# holds), then ClickHouse and MongoDB. docs/observability.md → Stopping ClickStack.

ENTRY="${CLICKSTACK_ENTRY:-/etc/local/entry.sh}"
LIMIT="${CLICKSTACK_STOP_LIMIT:-25}"   # seconds per step; two steps stay under stop_grace_period

log() { echo "clickstack-stop: $*"; }

# Busybox pgrep and pkill match the process name by substring; -x would compare the whole argv[0].
gone() { # seconds pattern...
  local end=$((SECONDS + $1)) name
  shift
  for name in "$@"; do
    while pgrep "$name" >/dev/null; do
      [ "$SECONDS" -lt "$end" ] || { log "$name still runs, giving up on it"; return 1; }
      sleep 0.2
    done
  done
}

stop() {
  trap '' TERM INT
  log "stopping the collector"
  pkill -TERM opampsupervisor
  gone "$LIMIT" opampsupervisor otelcontribcol && log "collector stopped"
  log "stopping ClickHouse and MongoDB"
  pkill -TERM clickhouse-serv
  pkill -TERM mongod
  gone "$LIMIT" clickhouse-serv mongod && log "ClickHouse and MongoDB stopped"
}

trap 'stop; exit 0' TERM INT
sh "$ENTRY" &
wait $!
status=$?
log "$ENTRY exited with $status"
stop
exit "$status"
