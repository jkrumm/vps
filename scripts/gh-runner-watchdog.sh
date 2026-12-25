#!/usr/bin/env bash
# =============================================================================
# Restart self-hosted Actions runners stuck in the listener's reconnect back-off.
#
# After a network outage the listener backs off up to ~3 h between broker retries and stays
# offline long after the network is back (2026-10-14: a 30 min peering fault, runners offline
# until restarted by hand). A unit counts as stuck when the last state line it logged is a
# `Runner connect error` older than STUCK_AFTER_S, the broker answers again, and no job is
# running. A restart logs `Listening for Jobs`, so a false positive restarts an idle runner once.
#
# An enabled runner unit that is failed, inactive or activating at two runs in a row (a crash loop:
# systemd never gives up on it) is not restarted here but reported: one push to the ntfy topic
# `alerts`, at most every REPEAT_SECS per unit while it stays down; an active unit resets that.
# DOMAIN and NTFY_TOKEN come from the service's EnvironmentFile (/etc/vps/disk-watch.env) and are needed only when a push is due.
# The state lives in the unit's root-only StateDirectory: a CI job must not be able to write it.
#
# Installed by scripts/setup-gh-runner.sh as /usr/local/sbin/gh-runner-watchdog plus a systemd
# timer (gh-runner-watchdog.timer, every 5 min); its output is in `journalctl -u
# gh-runner-watchdog`. Model: docs/gh-runner.md.
# =============================================================================
set -euo pipefail

STUCK_AFTER_S="${STUCK_AFTER_S:-600}"
REPEAT_SECS="${REPEAT_SECS:-21600}"
STATE_DIR="${STATE_DIRECTORY:-/var/lib/gh-runner-watchdog}"
BROKER="https://broker.actions.githubusercontent.com/health"
# The listener's own state lines (runner 2.338 wording). If a release rewords them, detection
# stops matching — the per-run summary's `0 in back-off` after an outage is the tell.
STATE_LINES='Runner connect error|Listening for Jobs|Running job|completed with result|reconnected'
STUCK_LINE='Runner connect error'

# A job in flight means the listener is connected; never kill it. Fails closed: an unreadable
# cgroup counts as busy. --full: without it long process lines are cut before the name.
job_running() {
  local procs
  procs="$(systemd-cgls --full --no-pager -u "$1" 2>&1)" || return 0
  grep -q 'Runner.Worker' <<<"${procs}"
}

# `busy <unit>`: exit 0 while a job runs (setup-gh-runner.sh asks before it restarts a runner).
if [[ "${1:-}" == "busy" ]]; then
  job_running "$2"
  exit
fi

now="$(date +%s)"
failed=0

# report_down UNIT STATE: one push, at most every REPEAT_SECS. The state is written only after a
# delivered push, so a failed one is retried at the next run.
report_down() {
  local unit="$1" state="$2" file="${STATE_DIR}/$1" last=0
  echo "${unit}: enabled but ${state}"
  [[ ! -f "${file}" ]] || last="$(cat "${file}")"
  ((now - last >= REPEAT_SECS)) || return 0
  if [[ -z "${DOMAIN:-}" || -z "${NTFY_TOKEN:-}" ]]; then
    echo "${unit}: DOMAIN or NTFY_TOKEN unset, push not sent (make cron-env-seed)" >&2
    return 1
  fi
  # -H @-: the token comes over stdin, not the command line every user of the host can list.
  curl -fsS --max-time 15 \
    -H @- \
    -H "Title: VPS runner ${state}" \
    -H "Priority: high" \
    -H "Tags: warning" \
    -d "${unit} is enabled but ${state}: its jobs queue until it runs. journalctl -u ${unit} -n 50" \
    "https://ntfy.${DOMAIN}/alerts" >/dev/null <<<"Authorization: Bearer ${NTFY_TOKEN}" || return 1
  mkdir -p "${STATE_DIR}"
  echo "${now}" >"${file}"
}

enabled="$(systemctl list-unit-files 'actions.runner.*' --type=service --state=enabled --no-legend --plain | awk '{print $1}')"
while IFS= read -r unit; do
  [[ -n "${unit}" ]] || continue
  # is-active exits non-zero for every state but active; its output is the answer.
  state="$(systemctl is-active "${unit}" || true)"
  marker="${STATE_DIR}/${unit}.activating"
  # One activating run is a restart in progress; the marker carries it to the next run.
  if [[ "${state}" == "activating" ]]; then
    if [[ -f "${marker}" ]]; then
      report_down "${unit}" "${state}" || failed=1
    else
      mkdir -p "${STATE_DIR}"
      : >"${marker}"
    fi
    continue
  fi
  rm -f "${marker}"
  case "${state}" in
    failed | inactive) report_down "${unit}" "${state}" || failed=1 ;;
    active) rm -f "${STATE_DIR}/${unit}" ;;
    deactivating | reloading) ;;
    *)
      echo "${unit}: state unreadable ('${state}')" >&2
      failed=1
      ;;
  esac
done <<<"${enabled}"

units="$(systemctl list-units 'actions.runner.*' --type=service --state=active --no-legend --plain | awk '{print $1}')"
[[ -n "${units}" ]] || exit "${failed}"

broker_up=""
checked=0 stuck=0 restarted=0

while IFS= read -r unit; do
  checked=$((checked + 1))
  last="$(journalctl -u "${unit}" -n 300 -o short-unix --no-pager | grep -E "${STATE_LINES}" | tail -1 || true)"
  [[ "${last}" == *"${STUCK_LINE}"* ]] || continue
  age=$((now - ${last%%.*}))
  ((age >= STUCK_AFTER_S)) || continue
  stuck=$((stuck + 1))
  job_running "${unit}" && continue

  if [[ -z "${broker_up}" ]]; then
    code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "${BROKER}" || true)"
    broker_up="$([[ "${code}" == "200" ]] && echo yes || echo no)"
  fi
  if [[ "${broker_up}" != "yes" ]]; then
    echo "${unit}: in reconnect back-off for ${age}s, broker still unreachable — waiting"
    continue
  fi

  # Re-check right before the restart: the broker may just have handed the listener a job.
  job_running "${unit}" && continue
  echo "${unit}: in reconnect back-off for ${age}s with the broker reachable — restarting"
  if systemctl restart "${unit}"; then
    restarted=$((restarted + 1))
  else
    echo "${unit}: restart failed" >&2
  fi
done <<<"${units}"

echo "checked ${checked} runner(s): ${stuck} in back-off, ${restarted} restarted"
exit "${failed}"
