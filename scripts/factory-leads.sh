#!/usr/bin/env bash
# =============================================================================
# The room for factory lead containers on this host: their own walled network, a capped slice, their
# folders and herdr-core, and the daily trim of what they leave. Idempotent.
#
#   make factory-leads ENV=prod    setup (root): everything below, and the boot unit
#   factory-leads boot             root, factory-leads.service: network, rules and slice again
#   factory-leads.sh trim          the deploy user, daily (cron/factory-leads)
#
# The walls, for every container on bridge br-leads (the internet stays open):
#   - DOCKER-USER drops to the private, carrier-grade NAT and link-local ranges: prod's containers,
#     the database and the provider's metadata address.
#   - mangle FORWARD drop out of tailscale0: tailscaled's ts-forward chain accepts that traffic in
#     FORWARD before DOCKER-USER sees it, and it never touches the mangle table.
#   - INPUT drop: no address of this host, tailnet and public ones included.
# The slice name has no dash: systemd reads `a-b.slice` as `b` inside `a.slice`, which would not be
# capped as written. The folder names are the contract of the factory's lead checkout and start.
# =============================================================================
set -euo pipefail
shopt -s nullglob

NETWORK=factory-leads
BRIDGE=br-leads
SLICE=factoryleads.slice
DROP_RANGES=(10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16)
FOLDERS=(hub out work ref accounts kit cache sock spool projects)
INSTALLER_URL=https://releases.herdr.dev/core/install.sh
IDLE_DAYS=14
SYSTEMD_DIR="${FACTORY_LEADS_SYSTEMD_DIR:-/etc/systemd/system}"
SBIN_DIR="${FACTORY_LEADS_SBIN_DIR:-/usr/local/sbin}"

die() {
  echo "✗ $*" >&2
  exit 1
}

require_root() {
  [[ "$(id -u)" -eq 0 ]] || die "run as root (sudo)"
}

# The deploy user owns the folders and herdr-core; the lead image's user has the same uid.
as_owner() {
  if [[ "$(id -un)" == "${OWNER}" ]]; then
    env HOME="${OWNER_HOME}" "$@"
  else
    runuser -u "${OWNER}" -- env -C / HOME="${OWNER_HOME}" "$@"
  fi
}

ensure_rule() { # table chain rule...
  local table="$1" chain="$2" out rc=0
  shift 2
  # 1 = no such rule; any other failure is a table that could not be read.
  out="$(iptables -w -t "${table}" -C "${chain}" "$@" 2>&1)" || rc=$?
  case "${rc}" in
    0) ;;
    1) iptables -w -t "${table}" -I "${chain}" "$@" ;;
    *) die "iptables -t ${table} -C ${chain} failed (${rc}): ${out}" ;;
  esac
}

# Before the network: the rules name the bridge, so no container ever runs without them.
ensure_walls() {
  local range
  for range in "${DROP_RANGES[@]}"; do
    ensure_rule filter DOCKER-USER -i "${BRIDGE}" -d "${range}" -j DROP
  done
  ensure_rule filter INPUT -i "${BRIDGE}" -j DROP
  ensure_rule mangle FORWARD -i "${BRIDGE}" -o tailscale0 -j DROP
  echo "  ✓ ${BRIDGE}: no private, tailnet or link-local range, no address of this host"
}

ensure_network() {
  local have found
  found="$(docker network ls -q --filter "name=^${NETWORK}\$")"
  if [[ -z "${found}" ]]; then
    docker network create --driver bridge --ipv6=false \
      -o "com.docker.network.bridge.name=${BRIDGE}" \
      -o com.docker.network.bridge.enable_icc=false "${NETWORK}" >/dev/null
  fi
  # One made otherwise would be outside the rules.
  have="$(docker network inspect --format '{{index .Options "com.docker.network.bridge.name"}} {{index .Options "com.docker.network.bridge.enable_icc"}} {{.EnableIPv6}}' "${NETWORK}")"
  [[ "${have}" == "${BRIDGE} false false" ]] || die "network ${NETWORK} is '${have}', want '${BRIDGE} false false': remove it (docker network rm ${NETWORK}) and re-run"
  echo "  ✓ network ${NETWORK} (${BRIDGE}, no traffic between containers)"
}

# write_unit <file name> <body>: true when it changed.
write_unit() {
  local file="${SYSTEMD_DIR}/$1"
  [[ ! -f "${file}" || "$(cat "${file}")" != "$2" ]] || return 1
  printf '%s\n' "$2" >"${file}" || die "could not write ${file}"
}

# Half of the 12 cores and 24 GB, and a fifth of system.slice's CPU weight under contention.
ensure_slice() {
  if write_unit "${SLICE}" "$(printf '[Unit]\nDescription=Factory lead containers: half the host at most, yield CPU to prod\n\n[Slice]\nCPUQuota=600%%\nMemoryMax=12G\nCPUWeight=20')"; then
    systemctl daemon-reload
  fi
  systemctl start "${SLICE}"
  echo "  ✓ ${SLICE} CPUQuota=600% MemoryMax=12G CPUWeight=20"
}

apply() {
  require_root
  ensure_walls
  ensure_network
  ensure_slice
}

setup() {
  require_root
  OWNER="${FACTORY_LEADS_USER:-${SUDO_USER:-jkrumm}}"
  OWNER_HOME="${FACTORY_LEADS_HOME:-$(getent passwd "${OWNER}" | cut -d: -f6)}"
  [[ -n "${OWNER_HOME}" ]] || die "no home for user ${OWNER}"

  apply

  local folder
  for folder in "${FOLDERS[@]}"; do
    as_owner mkdir -p "${OWNER_HOME}/factory-leads/${folder}"
  done
  as_owner chmod 0700 "${OWNER_HOME}/factory-leads/accounts"
  echo "  ✓ ${OWNER_HOME}/factory-leads/{$(IFS=,; echo "${FOLDERS[*]}")}"

  # No unit for herdr-core: the mini's redial starts it, and lingering keeps it up without a login.
  if ! as_owner test -x "${OWNER_HOME}/.local/bin/herdr-core"; then
    # shellcheck disable=SC2016
    as_owner sh -c 'set -e; tmp=$(mktemp -d); trap '\''rm -rf "$tmp"'\'' EXIT; curl -fsSL --max-time 120 "$1" -o "$tmp/install.sh"; sh "$tmp/install.sh"' _ "${INSTALLER_URL}"
  fi
  echo "  ✓ herdr-core in ${OWNER_HOME}/.local/bin"
  loginctl enable-linger "${OWNER}"

  # The boot unit runs a root-owned copy, never the deploy user's checkout.
  install -m 0755 "$(readlink -f "$0")" "${SBIN_DIR}/factory-leads"
  if write_unit factory-leads.service "$(printf '[Unit]\nDescription=Network walls and CPU/memory cap of the factory lead containers\nAfter=docker.service\nWants=docker.service\n\n[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=%s/factory-leads boot\n\n[Install]\nWantedBy=multi-user.target' "${SBIN_DIR}")"; then
    systemctl daemon-reload
  fi
  systemctl enable --quiet factory-leads.service
  systemctl restart factory-leads.service
  echo "  ✓ factory-leads.service enabled (runs again after a reboot)"
}

# --- trim ---------------------------------------------------------------------

# True when the path, or a file matching the find expression inside it, changed in the last IDLE_DAYS.
changed() { # path [find expression...]
  local path="$1" found
  shift
  # Unreadable is not idle: kept, and the run fails.
  if ! found="$(find "${path}" "$@" -mmin -$((IDLE_DAYS * 24 * 60)) -print -quit)"; then
    FAILED=1
    return 0
  fi
  [[ -n "${found}" ]]
}

# True when a container, running or stopped, mounts the directory, something in it, or a folder of the
# room that holds it. A mount above the room (the monitoring probe's /) says nothing about a checkout.
mounted() {
  local source
  while IFS= read -r source; do
    [[ "${source}" != "$1" && "${source}" != "$1"/* ]] || return 0
    [[ "${source}" != "${ROOT}" && "${source}" != "${ROOT}"/* ]] || [[ "$1" != "${source}"/* ]] || return 0
  done <<<"${MOUNTS}"
  return 1
}

remove() {
  # go's module cache and the like are read-only directories.
  # chmod -R follows a link given to it; rm removes the link itself.
  [[ -L "$1" ]] || chmod -R u+w "$1" || FAILED=1
  if rm -rf -- "$1"; then
    echo "removed ${1#"${ROOT}/"}"
  else
    echo "could not remove $1" >&2
    FAILED=1
  fi
}

trim() {
  ROOT="${FACTORY_LEADS_DIR:-${HOME}/factory-leads}"
  FAILED=0
  [[ -d "${ROOT}" ]] || die "${ROOT} does not exist (make factory-leads)"
  ROOT="$(readlink -f "${ROOT}")"
  local ids dir name entry
  # Unknown mounts = nothing goes.
  ids="$(docker ps -aq)" || die "docker ps failed, nothing removed"
  MOUNTS=""
  if [[ -n "${ids}" ]]; then
    # shellcheck disable=SC2086
    MOUNTS="$(docker inspect --format '{{range .Mounts}}{{println .Source}}{{end}}' ${ids})" || die "docker inspect failed, nothing removed"
  fi
  echo "=== $(date -u +%FT%TZ)"

  # Checkouts and their out repos.
  for dir in "${ROOT}"/work/* "${ROOT}"/out/*; do
    mounted "${dir}" || changed "${dir}" || remove "${dir}"
  done

  # Transcripts (projects/<cwd with - for />): kept while the attempt still has its checkout.
  for dir in "${ROOT}"/projects/*; do
    name="${dir##*/}"
    name="${name#-factory-work-}"
    [[ ! -e "${ROOT}/work/${name}" ]] || continue
    changed "${dir}" || remove "${dir}"
  done

  # Package caches, laid out cache/<tool>/<entry>, an @scope holding its entries one level down.
  # A directory's mtime is when the entry was unpacked; the files inside keep the tarball's.
  for entry in "${ROOT}"/cache/*/* "${ROOT}"/cache/*/@*/*; do
    # Leads write the cache: a link on the way to an entry would lead the removal out of it.
    [[ "$(readlink -f "${entry%/*}")" == "${entry%/*}" ]] || continue
    # The scope itself is no entry, its children are.
    [[ "${entry##*/}" != @* || "${entry##*/}" == @*@* || -L "${entry}" ]] || continue
    [[ -e "${entry}" || -L "${entry}" ]] || continue
    changed "${entry}" \( -path "${entry}" -o -type d \) || remove "${entry}"
  done
  exit "${FAILED}"
}

case "${1:-}" in
  setup) setup ;;
  boot) apply ;;
  trim) trim ;;
  *)
    echo "usage: $0 setup|boot|trim" >&2
    exit 2
    ;;
esac
