#!/usr/bin/env bash
# Proves clickstack/stop-order.sh with stub pgrep, pkill and entry script: a TERM stops the collector first and
# ClickHouse and MongoDB only once it is gone; a process that will not stop is given up on; an entry script that
# exits on its own stops the same way and keeps its exit code.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
fail=0
root=$(mktemp -d); trap 'rm -rf "$root"' EXIT

# "Running" is a file per process name. A TERM removes it, the collector's only after a flush.
cat > "$root/pkill" <<'STUB'
#!/usr/bin/env bash
name=$2
echo "term $name" >> "$STATE/events"
case "$name" in
  opampsupervisor)
    ( sleep 0.5; echo flushed >> "$STATE/events"; rm -f "$STATE/run.opampsupervisor" "$STATE/run.otelcontribcol" ) >/dev/null 2>&1 & ;;
  *) [ "${STUCK:-}" = "$name" ] || rm -f "$STATE/run.$name" ;;
esac
STUB
cat > "$root/pgrep" <<'STUB'
#!/usr/bin/env bash
[ -e "$STATE/run.$1" ]
STUB
cat > "$root/entry.sh" <<'STUB'
[ -z "${ENTRY_EXIT:-}" ] || exit "$ENTRY_EXIT"
echo up >> "$STATE/events"
exec sleep 5
STUB
chmod +x "$root/pkill" "$root/pgrep"

start() {
  export STATE="$root/$1"; mkdir -p "$STATE"
  touch "$STATE"/run.{opampsupervisor,otelcontribcol,clickhouse-serv,mongod} "$STATE/events"
  PATH="$root:$PATH" CLICKSTACK_ENTRY="$root/entry.sh" CLICKSTACK_STOP_LIMIT=2 \
    bash "$here/../clickstack/stop-order.sh" > "$STATE/log" 2>&1 &
  pid=$!
}
term_when_up() {
  for _ in $(seq 100); do grep -q '^up$' "$STATE/events" && break; sleep 0.1; done
  kill -TERM "$pid"
}
check() {
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected [$2], got [$3]"; cat "$STATE/log"; fail=1; fi
}
events() { grep -v '^up$' "$STATE/events" | tr '\n' ',' ; }
order='term opampsupervisor,flushed,term clickhouse-serv,term mongod,'

start term; term_when_up; wait "$pid"; rc=$?
check "a TERM exits 0" 0 "$rc"
check "the collector has flushed before the stores are told to stop" "$order" "$(events)"
STUCK=mongod; export STUCK
start stuck; term_when_up; wait "$pid"; rc=$?
unset STUCK
check "a process that will not stop does not hold the stop" 0 "$rc"
check "and is named" 1 "$(grep -c 'mongod still runs' "$STATE/log")"

ENTRY_EXIT=3; export ENTRY_EXIT
start crash; wait "$pid"; rc=$?
unset ENTRY_EXIT
check "an entry script that exits keeps its code" 3 "$rc"
check "and stops in the same order" "$order" "$(events)"

exit "$fail"
