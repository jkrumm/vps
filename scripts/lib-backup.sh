#!/usr/bin/env bash
# Shared by the backup and restore scripts (sourced, not run).

# Push a result to an Uptime Kuma push monitor: kuma_push <url> <up|down> <msg>.
# Three tries, then the last error is logged. Always returns 0: a failed push must not make a good
# backup exit non-zero and report itself down through the caller's EXIT trap.
kuma_push() {
  local url="${1%%\?*}" status="$2" msg="$3" attempt err=""
  [[ -n "${url}" ]] || return 0
  for attempt in 1 2 3; do
    # -K: the push URL holds the monitor's token, so it is a curl config on a descriptor, not an argument.
    err=$(curl -fsSL --max-time 10 -o /dev/null \
      -K <(printf 'url = "%s"\n' "${url}?status=${status}&msg=${msg}&ping=") 2>&1) && return 0
    [[ ${attempt} -eq 3 ]] || sleep "${KUMA_RETRY_DELAY:-10}"
  done
  echo "Kuma push (${status}) failed after 3 tries: ${err}"
  return 0
}

# A gzipped mariadb-dump is whole: the stream is intact and ends with the "Dump completed" line.
sql_dump_complete() {
  gzip -t "$1" && grep -q '^-- Dump completed' <<<"$(gzip -dc "$1" | tail -n 5)"
}
