#!/usr/bin/env bash
# =============================================================================
# The user for test steps the mini sends to this host: `steps`, in neither the docker nor the sudo
# group, with its own ROOTLESS Docker, so a mistake in a step reaches no prod container. Reached over
# the tailnet SSH identity; no key is made. Idempotent; `--remove` takes all of it away.
#
#   make step-user-setup ENV=prod
#   make step-user-remove ENV=prod    # deletes the home, the step folder and its images included
#
# Model: docs/gh-runner.md → Test steps.
# =============================================================================
set -euo pipefail

STEP_USER="steps"
STEP_HOME="/home/${STEP_USER}"
# Beside the deploy user's 100000 block and gh-runner's 200000 block.
SUBID_RANGE="300000-365535"
# CPU weight of user.slice against system.slice's default 100: ssh sessions and every rootless
# daemon's containers (this user's, the runners' image builds) yield to prod.
USER_CPU_WEIGHT=20
CPU_DROPIN="/etc/systemd/system/user.slice.d/50-yield-to-prod.conf"

die() {
  echo "✗ $*" >&2
  exit 1
}

[[ "$(id -u)" -eq 0 ]] || die "run as root (sudo)"

# shellcheck source=scripts/lib-rootless-user.sh
source "$(dirname "$(readlink -f "$0")")/lib-rootless-user.sh"

ensure_user_cpu_weight() {
  local body
  body="$(printf '[Slice]\nCPUWeight=%s' "${USER_CPU_WEIGHT}")"
  if [[ "$(cat "${CPU_DROPIN}" 2>/dev/null)" != "${body}" ]]; then
    install -d "$(dirname "${CPU_DROPIN}")"
    printf '%s\n' "${body}" >"${CPU_DROPIN}"
    systemctl daemon-reload
  fi
  echo "  ✓ user.slice CPUWeight=${USER_CPU_WEIGHT} (system.slice 100)"
}

setup() {
  ensure_rootless_user "${STEP_USER}" "${STEP_HOME}" "Test steps sent by the mini" "${SUBID_RANGE}"
  ensure_user_net "${STEP_USER}" "${SUBID_RANGE}" steps steps-net \
    "Refuse test steps the production containers" setup-step-user.sh
  echo "  ✓ steps-net.service: steps reach loopback (not :4319) and the internet, not prod's networks"
  ensure_user_cpu_weight
}

# Process ids of the user and of its subordinate ids. Filtered here: the range as a pkill argument is
# longer than one argument may be.
step_pids() {
  ps -eo pid=,uid= | awk -v uid="$1" -v lo="${SUBID_RANGE%-*}" -v hi="${SUBID_RANGE#*-}" \
    '$2 == uid || ($2 >= lo && $2 <= hi) { print $1 }'
}

# The user's processes end before its network rule goes: no moment in which one runs without it.
remove() {
  if id "${STEP_USER}" >/dev/null 2>&1; then
    local uid pids
    uid="$(id -u "${STEP_USER}")"
    loginctl disable-linger "${STEP_USER}"
    systemctl stop "user@${uid}.service"
    for _ in $(seq 1 30); do
      pids="$(step_pids "${uid}")"
      [[ -n "${pids}" ]] || break
      # One that ended since the listing makes kill fail; the next listing is the verdict.
      # shellcheck disable=SC2086
      kill -KILL ${pids} || true
      sleep 1
    done
    pids="$(step_pids "${uid}")"
    [[ -z "${pids}" ]] || die "${STEP_USER} still runs processes (${pids//$'\n'/ }); its network rule stays"
    # userdel also drops the subordinate id ranges.
    userdel -r "${STEP_USER}"
    echo "  ✓ ${STEP_USER} and ${STEP_HOME} removed"
  fi
  if [[ -f /etc/systemd/system/steps-net.service ]]; then
    systemctl disable --quiet steps-net.service
    systemctl stop steps-net.service
  fi
  rm -f /etc/systemd/system/steps-net.service /etc/steps-net.nft "${CPU_DROPIN}"
  local tables
  tables="$(nft list tables)"
  if grep -qx 'table inet steps' <<<"${tables}"; then
    nft delete table inet steps
  fi
  systemctl daemon-reload
  echo "  ✓ network rule and user.slice weight removed"
}

case "${1:-}" in
  "") setup ;;
  --remove) remove ;;
  *) die "usage: $0 [--remove]" ;;
esac
