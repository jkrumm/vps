#!/usr/bin/env bash
# =============================================================================
# Self-hosted GitHub Actions runners for jkrumm's PRIVATE repos — one registration per repo and
# instance.
# Idempotent. Run via make (it sudo's this script), from a machine with an authenticated `gh`:
#
#   R=jkrumm/<repo>
#   gh api -X POST repos/$R/actions/runners/registration-token --jq .token \
#     | ssh vps "cd ~/vps && make gh-runner-setup ENV=prod REPO=$R"
#   gh api -X POST repos/$R/actions/runners/remove-token --jq .token \
#     | ssh vps "cd ~/vps && make gh-runner-remove ENV=prod REPO=$R"
#
# N=<n> (default 1) adds or removes a further instance of the same repo (`vps-<repo>-<n>`), so
# its parallel jobs stop queuing behind each other; gh-runner-sync.sh keeps the per-repo count.
#
# `make gh-runner-sync` (scripts/gh-runner-sync.sh) does the first for every runner a private
# repo with workflows is missing. `reapply` re-runs setup for every installed runner (no token). The token travels over stdin (never ssh/make argv); only
# config.sh itself takes it as an argument, for the seconds it runs. A personal GitHub account
# has no account-level runners, hence one registration per repo. Model + lifecycle:
# docs/gh-runner.md.
#
# Isolation: the `gh-runner` system user is NOT in the docker or sudo groups. Jobs build images
# against its own ROOTLESS Docker daemon (user namespace, ~gh-runner/.local/share/docker), so a
# job can neither reach the prod daemon (root-equivalent: every container, every env secret) nor
# read /home/<deploy-user> (0750, re-asserted below) where the op-injected apps/*/.env live.
# Its processes run in the host's network, so an nftables table refuses them prod's containers, the
# host's own addresses except loopback, and ClickStack's unauthed OTLP port there (ensure_runner_net).
# The user, its daemon and the rule are built by lib-rootless-user.sh, shared with setup-step-user.sh.
# All of this host's runners share that user and daemon: the repos have one owner, the boundary
# that matters is runner ↔ prod.
# =============================================================================
set -euo pipefail

ACTION="${1:-}"
GH_REPO="${2:-}"
INSTANCE="${3:-1}"
RUNNER_USER="gh-runner"
RUNNER_LABELS="vps"
# Install version — runners self-update after registration (one with updates disabled stops
# receiving jobs ~30 days after the next release), so this pins first install only.
RUNNER_VERSION="2.338.0"
RUNNER_SHA256="af4b794c1bc41d73d40535e3fe092a39f9679cd8d965954c2aca25a05ca41d32"
# CPU weight of ghrunner.slice against system.slice's default 100 (ensure_ci_slice).
CI_CPU_WEIGHT=20
# Distinct from the deploy user's 100000:65536 block.
SUBID_RANGE="200000-265535"

die() {
  echo "✗ $*" >&2
  exit 1
}

[[ "$(id -u)" -eq 0 ]] || die "run as root (sudo)"

# shellcheck source=scripts/lib-rootless-user.sh
source "$(dirname "$(readlink -f "$0")")/lib-rootless-user.sh"

# After a change to this script: re-assert every installed runner (`<repo>@<n>` → instance n).
# Registered runners need no token, so stdin is closed.
if [[ "${ACTION}" == "reapply" ]]; then
  failed=0
  while IFS= read -r base; do
    instance=1
    [[ "${base}" != *@* ]] || instance="${base#*@}"
    echo "→ ${base}"
    # One busy or broken runner must not keep the others from theirs.
    "$(readlink -f "$0")" setup "jkrumm/${base%@*}" "${instance}" </dev/null || failed=$((failed + 1))
  done < <(runuser -u "${RUNNER_USER}" -- bash -c 'for dir in "$1"/*/; do [[ ! -f "${dir}.runner" ]] || basename "${dir}"; done' _ "/home/${RUNNER_USER}/runners")
  [[ "${failed}" -eq 0 ]] || die "${failed} runner(s) not applied (busy or failed, see above): re-run when idle"
  exit 0
fi
# Leading alphanumeric: no `.`/`..` segment can turn RUNNER_DIR (rm -rf'd by remove) into a parent.
[[ "${GH_REPO}" =~ ^jkrumm/[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "REPO=jkrumm/<repo> required (got '${GH_REPO}')"
[[ "${INSTANCE}" =~ ^[1-9]$ ]] || die "N=1..9 required (got '${INSTANCE}')"

REPO_NAME="${GH_REPO#*/}"
RUNNER_NAME="vps-${REPO_NAME}"
RUNNER_HOME="/home/${RUNNER_USER}"
RUNNER_DIR="${RUNNER_HOME}/runners/${REPO_NAME}"
# Instance 1 keeps the original name and directory (gh-runner-sync.sh mirrors the name rule).
# `@` cannot occur in a repo name, so no instance directory collides with another repo's.
if [[ "${INSTANCE}" != "1" ]]; then
  RUNNER_NAME="vps-${REPO_NAME}-${INSTANCE}"
  RUNNER_DIR="${RUNNER_DIR}@${INSTANCE}"
fi
# Derived, never read back from the install dir, which jobs can write.
SERVICE="actions.runner.jkrumm-${REPO_NAME}.${RUNNER_NAME}.service"
UNIT="/etc/systemd/system/${SERVICE}"
WATCHDOG_SRC="$(dirname "$(readlink -f "$0")")/gh-runner-watchdog.sh"

read_token() {
  local token=""
  [[ -t 0 ]] || IFS= read -r token || true
  [[ -n "${token}" ]] || die "pipe a $1 token on stdin (see the header of $0)"
  printf '%s' "${token}"
}

# Everything in gh-runner's home goes through these two (lib-rootless-user.sh says why).
as_runner() {
  as_user "${RUNNER_USER}" "$@"
}

runner_has() {
  user_has "${RUNNER_USER}" "$@"
}

# A runner on a public repo runs any fork PR's code on the prod host. Fails closed: the
# unauthenticated API must answer 404 (how it reports a private repo); a 200 means public, and
# anything else (rate limit, outage) refuses to register. Called before first registration only.
assert_private() {
  local code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 "https://api.github.com/repos/${GH_REPO}" || true)"
  case "${code}" in
    404) ;;
    200) die "${GH_REPO} is PUBLIC — never register a self-hosted runner on a public repo" ;;
    *) die "could not confirm ${GH_REPO} is private (GitHub API answered '${code}') — retry later" ;;
  esac
}

remove() {
  if ! runner_has -d "${RUNNER_DIR}"; then
    echo "  ${RUNNER_DIR} does not exist — nothing to remove"
    return
  fi
  # Tolerates a half-installed or half-removed runner: every step is skipped once done.
  local token=""
  if runner_has -f "${RUNNER_DIR}/.runner"; then
    token="$(read_token remove)"
  fi
  if [[ -f "${UNIT}" ]]; then
    systemctl disable --now --quiet "${SERVICE}"
    rm -f "${UNIT}"
  fi
  rm -rf "${UNIT}.d"
  systemctl daemon-reload
  # config.sh refuses to unregister while .service says a service is installed.
  as_runner rm -f "${RUNNER_DIR}/.service"
  if [[ -n "${token}" ]]; then
    as_runner env -C "${RUNNER_DIR}" ./config.sh remove --token "${token}"
  fi
  # rootlesskit: containers leave files owned by gh-runner's subuids, which it can delete only there.
  as_runner rootlesskit rm -rf -- "${RUNNER_DIR}"
  echo "  ✓ ${RUNNER_NAME} unregistered, its service and directory removed (user + rootless Docker kept)"
}

# CI yields to prod. All runners (and every job process they start) live in one slice whose CPU
# weight is a fifth of system.slice's (prod containers, dockerd, traefik): idle CPU is still all
# CI's, but under contention prod keeps >= 5/6 of the host. No cap, so nothing is wasted. Measured
# 2026-11-17: load 19-27 on 12 cores for 4 h (idle 10-18 %), edge p50 still 2-13 ms.
# A weight change on a loaded slice applies live; moving a runner into it needs its restart.
# The name has no dash: systemd reads `a-b.slice` as `b` inside `a.slice`, whose own weight stays 100.
ensure_ci_slice() {
  local unit=/etc/systemd/system/ghrunner.slice body
  # Leftover of the first version, which was named with a dash and weighed nothing.
  if [[ -f /etc/systemd/system/gh-runner.slice ]]; then
    rm -f /etc/systemd/system/gh-runner.slice
  fi
  body="$(printf '[Unit]\nDescription=GitHub Actions runners (private repos): yield CPU to prod\n\n[Slice]\nCPUWeight=%s' "${CI_CPU_WEIGHT}")"
  if [[ "$(cat "${unit}" 2>/dev/null)" != "${body}" ]]; then
    printf '%s\n' "${body}" >"${unit}"
    systemctl daemon-reload
  fi
  echo "  ✓ ghrunner.slice CPUWeight=${CI_CPU_WEIGHT} (system.slice 100)"
}

# The network half of runner ↔ prod (ensure_user_net in lib-rootless-user.sh).
ensure_runner_net() {
  ensure_user_net "${RUNNER_USER}" "${SUBID_RANGE}" gh_runner gh-runner-net \
    "Refuse GitHub Actions jobs the production containers" setup-gh-runner.sh
  echo "  ✓ gh-runner-net.service: jobs reach loopback (not :4319) and the internet, not prod's networks"
}

# Auto-recovery from the listener's multi-hour reconnect back-off (scripts/gh-runner-watchdog.sh).
# Root runs a root-owned copy, never the deploy user's checkout.
ensure_watchdog() {
  install -o root -g root -m 0755 "${WATCHDOG_SRC}" /usr/local/sbin/gh-runner-watchdog
  local unit=/etc/systemd/system/gh-runner-watchdog
  local svc_body timer_body
  svc_body="$(printf '[Unit]\nDescription=Restart GitHub Actions runners stuck in reconnect back-off, report dead ones\n\n[Service]\nType=oneshot\nEnvironmentFile=-/etc/vps/disk-watch.env\nStateDirectory=gh-runner-watchdog\nStateDirectoryMode=0700\nExecStart=/usr/local/sbin/gh-runner-watchdog')"
  timer_body="$(printf '[Unit]\nDescription=Check GitHub Actions runners every 5 minutes\n\n[Timer]\nOnBootSec=5min\nOnUnitActiveSec=5min\n\n[Install]\nWantedBy=timers.target')"
  if [[ "$(cat "${unit}.service" 2>/dev/null)" != "${svc_body}" || "$(cat "${unit}.timer" 2>/dev/null)" != "${timer_body}" ]]; then
    printf '%s\n' "${svc_body}" >"${unit}.service"
    printf '%s\n' "${timer_body}" >"${unit}.timer"
    systemctl daemon-reload
  fi
  systemctl enable --now --quiet gh-runner-watchdog.timer
  echo "  ✓ gh-runner-watchdog.timer active"
}

# One HOME per runner, for one reason: setup-bun always installs to $HOME/.bun/bin, so under a shared
# HOME two jobs with different pins rewrite one binary while the other runs it (ETXTBSY). Only the
# Bun binary is private; the tool caches are symlinks to gh-runner's home, so docs/disk.md's bounds
# hold.
ensure_job_home() {
  local home="$1" entry
  as_runner mkdir -p "${home}/.bun"
  for entry in .cache .config .docker .local .npm .bun/install; do
    as_runner mkdir -p "${RUNNER_HOME}/${entry}"
    if [[ "$(as_runner readlink "${home}/${entry}")" != "${RUNNER_HOME}/${entry}" ]]; then
      # A job that deleted the link leaves a real directory in its place: a private cache, disposable.
      runner_has -L "${home}/${entry}" || as_runner rm -rf "${home}/${entry}"
      as_runner ln -sfnT "${RUNNER_HOME}/${entry}" "${home}/${entry}"
    fi
  done
}

# Browser tests: the system libraries headless Chromium and WebKit link against (docs/gh-runner.md →
# Browser tests). Jobs have no sudo, so `playwright install --with-deps` cannot do this itself.
# The lists are Playwright's own for ubuntu24.04 chromium and webkit (nativeDeps in
# playwright-core), plus its base fonts (webkit adds only what chromium does not name); Firefox
# and Xvfb (headed) are left out. NEEDRESTART_MODE=l: needrestart is
# set to restart services on its own here, and an apt run on this host must never restart prod's.
ensure_browser_libs() {
  local pkgs=(
    libasound2t64 libatk-bridge2.0-0t64 libatk1.0-0t64 libatspi2.0-0t64 libcairo2 libcups2t64
    libdbus-1-3 libdrm2 libgbm1 libglib2.0-0t64 libnspr4 libnss3 libpango-1.0-0 libx11-6 libxcb1
    libxcomposite1 libxdamage1 libxext6 libxfixes3 libxkbcommon0 libxrandr2
    libfontconfig1 libfreetype6 fonts-liberation
    # WebKit
    gstreamer1.0-libav gstreamer1.0-plugins-bad gstreamer1.0-plugins-base gstreamer1.0-plugins-good
    libatomic1 libavif16 libcairo-gobject2 libenchant-2-2 libepoxy0 libevent-2.1-7t64 libflite1
    libgdk-pixbuf-2.0-0 libgles2 libgstreamer-gl1.0-0 libgstreamer-plugins-bad1.0-0
    libgstreamer-plugins-base1.0-0 libgstreamer1.0-0 libgtk-4-1 libharfbuzz-icu0 libharfbuzz0b
    libhyphen0 libicu74 libjpeg-turbo8 liblcms2-2 libmanette-0.2-0 libopus0 libpangocairo-1.0-0
    libpng16-16t64 libsecret-1-0 libvpx9 libwayland-client0 libwayland-egl1 libwayland-server0
    libwebp7 libwebpdemux2 libwoff1 libx264-164 libxml2 libxslt1.1
  )
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get install -y -qq \
    --no-install-recommends --no-upgrade --no-remove "${pkgs[@]}" </dev/null >/dev/null
  echo "  ✓ headless Chromium and WebKit system libraries present"
}

# PostgreSQL 16 server binaries (initdb, pg_ctl in /usr/lib/postgresql/16/bin) for a job that starts
# its own private cluster (docs/gh-runner.md → PostgreSQL server binaries). No cluster and no running
# server on the host: postgresql-common goes in first, so its createcluster.conf can say so before the
# server package's postinst would create `16 main`.
ensure_postgres_server() {
  local conf=/etc/postgresql-common/createcluster.conf
  local apt=(env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
    apt-get install -y -qq --no-install-recommends --no-upgrade --no-remove)
  "${apt[@]}" postgresql-common </dev/null >/dev/null
  if ! grep -qx 'create_main_cluster = false' "${conf}"; then
    sed -i '/^create_main_cluster[[:space:]]*=/d' "${conf}"
    echo 'create_main_cluster = false' >>"${conf}"
  fi
  "${apt[@]}" postgresql-16 </dev/null >/dev/null
  echo "  ✓ PostgreSQL 16 server binaries present (no cluster)"
}

# True when one of the files was written after the unit's last start, so the running service does not
# have it yet. Read from disk, not from this run's edits: a restart skipped for a job stays due.
started_before() {
  local svc="$1" started
  shift
  started="$(date -d "$(systemctl show -p ActiveEnterTimestamp --value "${svc}")" +%s)"
  [[ "$(as_runner stat -c %Y "$@" | sort -n | tail -1)" -gt "${started}" ]]
}

setup() {
  # Read the token before anything else touches stdin (apt and installdependencies.sh would eat it).
  local token=""
  if ! runner_has -f "${RUNNER_DIR}/.runner"; then
    token="$(read_token registration)"
    assert_private
  fi
  ensure_rootless_user "${RUNNER_USER}" "${RUNNER_HOME}" "GitHub Actions runners (private repos)" "${SUBID_RANGE}"
  ensure_runner_net
  ensure_browser_libs
  ensure_postgres_server
  ensure_watchdog
  ensure_ci_slice

  local uid
  uid="$(id -u "${RUNNER_USER}")"

  if ! runner_has -x "${RUNNER_DIR}/config.sh"; then
    local tarball log deps
    tarball="$(mktemp)"
    log="$(mktemp)"
    curl -fsSL --connect-timeout 20 --max-time 600 -o "${tarball}" \
      "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz"
    echo "${RUNNER_SHA256}  ${tarball}" | sha256sum -c --quiet
    as_runner mkdir -p "${RUNNER_DIR}"
    as_runner chmod 0750 "${RUNNER_HOME}/runners" "${RUNNER_DIR}"
    runuser -u "${RUNNER_USER}" -- tar -xzf - -C "${RUNNER_DIR}" <"${tarball}"
    # Root runs its own copy from the verified tarball, never the one in the install dir.
    deps="$(mktemp -d)"
    tar -xzf "${tarball}" -C "${deps}" ./bin/installdependencies.sh
    rm -f "${tarball}"
    if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l "${deps}/bin/installdependencies.sh" </dev/null >"${log}" 2>&1; then
      cat "${log}" >&2
      rm -rf "${log}" "${deps}"
      die "installdependencies.sh failed"
    fi
    rm -rf "${log}" "${deps}"
    echo "  ✓ runner ${RUNNER_VERSION} unpacked into ${RUNNER_DIR} (sha256 verified)"
  fi

  local registered_now=0
  if runner_has -f "${RUNNER_DIR}/.runner"; then
    echo "  ${RUNNER_NAME} already registered"
  else
    registered_now=1
    as_runner env -C "${RUNNER_DIR}" ./config.sh --unattended --replace \
      --url "https://github.com/${GH_REPO}" --token "${token}" \
      --name "${RUNNER_NAME}" --labels "${RUNNER_LABELS}" --work _work
    echo "  ✓ registered ${RUNNER_NAME} on ${GH_REPO} (labels: self-hosted, Linux, X64, ${RUNNER_LABELS})"
  fi

  # The runner loads its install dir's .env into every job: point `docker` at the rootless socket
  # and HOME at the runner's own (ensure_job_home).
  # Only write what differs: a newer mtime is what restarts the service below.
  local env_file="${RUNNER_DIR}/.env" job_home="${RUNNER_DIR}/home"
  ensure_job_home "${job_home}"
  as_runner bash -c '
    set -euo pipefail
    file="$1"
    shift
    [[ -f "${file}" ]] || touch "${file}"
    for want; do
      if ! grep -qx "${want}" "${file}"; then
        sed -i "/^${want%%=*}=/d" "${file}"
        echo "${want}" >>"${file}"
      fi
    done
  ' _ "${env_file}" "DOCKER_HOST=unix:///run/user/${uid}/docker.sock" "HOME=${job_home}"

  # What `svc.sh install` does, without running that job-writable script as root. The unit is its
  # template's text; the install dir's copies are for the runner itself (runsvc.sh is what it starts,
  # .service is how config.sh knows a service exists).
  runner_has -f "${RUNNER_DIR}/runsvc.sh" ||
    as_runner install -m 0755 "${RUNNER_DIR}/bin/runsvc.sh" "${RUNNER_DIR}/runsvc.sh"
  runner_has -f "${RUNNER_DIR}/.service" ||
    as_runner tee "${RUNNER_DIR}/.service" <<<"${SERVICE}" >/dev/null
  local unit_body
  unit_body="$(printf '[Unit]\nDescription=GitHub Actions Runner (jkrumm-%s.%s)\nAfter=network-online.target\n\n[Service]\nExecStart=%s/runsvc.sh\nUser=%s\nWorkingDirectory=%s\nKillMode=process\nKillSignal=SIGTERM\nTimeoutStopSec=5min\n\n[Install]\nWantedBy=multi-user.target' \
    "${REPO_NAME}" "${RUNNER_NAME}" "${RUNNER_DIR}" "${RUNNER_USER}" "${RUNNER_DIR}")"
  if [[ "$(cat "${UNIT}" 2>/dev/null)" != "${unit_body}" ]]; then
    printf '%s\n' "${unit_body}" >"${UNIT}"
    systemctl daemon-reload
  fi

  # Jobs need the rootless daemon, which lives in the user's systemd instance. The unit has
  # Restart=no: a killed runsvc.sh (OOM, crash) would leave the runner offline for good. A clean
  # exit (stop, the listener's own "no retry needed") stays down.
  # PrivateTmp: Bun links `node` at a hardcoded /tmp/bun-node-<revision> and re-links it to whichever
  # binary runs, so runners sharing /tmp pull it from under each other (docs/gh-runner.md → /tmp).
  local dropin="${UNIT}.d/rootless-docker.conf" dropin_body
  dropin_body="$(printf '[Unit]\nWants=user@%s.service\nAfter=user@%s.service\n\n[Service]\nSlice=ghrunner.slice\nRestart=on-failure\nRestartSec=30\nPrivateTmp=yes' "${uid}" "${uid}")"
  if [[ "$(cat "${dropin}" 2>/dev/null)" != "${dropin_body}" ]]; then
    install -d "$(dirname "${dropin}")"
    printf '%s\n' "${dropin_body}" >"${dropin}"
    systemctl daemon-reload
  fi

  systemctl enable --quiet "${SERVICE}"
  if ! systemctl is-active --quiet "${SERVICE}"; then
    systemctl start "${SERVICE}"
  elif [[ "${registered_now}" -eq 1 ]] || started_before "${SERVICE}" "${UNIT}" "${dropin}" "${env_file}"; then
    if bash "${WATCHDOG_SRC}" busy "${SERVICE}"; then
      echo "  ! ${SERVICE} is running a job — restart pending, re-run when idle" >&2
      return 1
    fi
    systemctl restart "${SERVICE}"
  fi
  systemctl is-active --quiet "${SERVICE}" || die "${SERVICE} is not active — journalctl -u ${SERVICE} -n 50"
  echo "  ✓ ${SERVICE} active"
}

case "${ACTION}" in
  setup) setup ;;
  remove) remove ;;
  *) die "usage: $0 setup|remove jkrumm/<repo> [instance] | reapply  (token on stdin)" ;;
esac
