#!/usr/bin/env bash
# Sourced by setup-gh-runner.sh and setup-step-user.sh: an unprivileged user with a rootless Docker of
# its own, and the network rule that keeps it off prod. The caller sets `set -euo pipefail`, defines
# die() and runs as root.

# Root executes nothing from such a user's home and neither tests, reads nor writes a path in it: its
# processes can swap any of them for their own script or a symlink. Everything there goes through these two.
as_user() {
  local user="$1" uid home
  shift
  uid="$(id -u "${user}")"
  home="$(getent passwd "${user}" | cut -d: -f6)"
  runuser -u "${user}" -- env -C / HOME="${home}" XDG_RUNTIME_DIR="/run/user/${uid}" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" "$@"
}

# `test` as the user; false while the user does not exist yet.
user_has() {
  local user="$1"
  shift
  id "${user}" >/dev/null 2>&1 && runuser -u "${user}" -- test "$@"
}

# ensure_rootless_user <user> <home> <gecos> <subid-range as first-last>
ensure_rootless_user() {
  local user="$1" home="$2" gecos="$3" range="$4"
  # NEVER let this upgrade the prod Docker packages: an unpinned `apt-get install
  # docker-ce-rootless-extras` drags docker-ce to the latest release and restarts dockerd, and
  # with live-restore every socket-proxy keeps a stale docker.sock mount (RollHook, Traefik's
  # Docker provider and Watchtower all go blind — 2026-10-14). Install only what is missing,
  # rootless-extras pinned to the docker-ce version already running.
  # libatomic1: the prebuilt Node that tools fetch for themselves (pyright-python, setup-node) links against it.
  local pkgs=(--no-upgrade uidmap slirp4netns libatomic1 nftables)
  if ! grep -q 'install ok installed' <<<"$(dpkg-query -W -f '${Status}' docker-ce-rootless-extras 2>/dev/null)"; then
    pkgs+=("docker-ce-rootless-extras=$(dpkg-query -W -f '${Version}' docker-ce)")
  fi
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkgs[@]}" </dev/null >/dev/null

  if id "${user}" >/dev/null 2>&1; then
    echo "  ${user} already exists"
  else
    adduser --system --group --disabled-password --shell /bin/bash \
      --home "${home}" --gecos "${gecos}" "${user}"
    echo "  ✓ created ${user}"
  fi

  # Re-assert the no-privilege invariants on every run (drift from a manual edit).
  local grp
  for grp in docker sudo; do
    if grep -qx "${grp}" <<<"$(id -nG "${user}" | tr ' ' '\n')"; then
      gpasswd -d "${user}" "${grp}"
    fi
  done
  chmod 0750 "${home}"
  local deploy_user deploy_home
  deploy_user="${SUDO_USER:-jkrumm}"
  deploy_home="$(getent passwd "${deploy_user}" | cut -d: -f6)"
  chmod o-rwx "${deploy_home}"
  echo "  ✓ ${deploy_home} not world-traversable"

  grep -q "^${user}:" /etc/subuid || usermod --add-subuids "${range}" "${user}"
  grep -q "^${user}:" /etc/subgid || usermod --add-subgids "${range}" "${user}"
  # The network rule names this range: any other one would be a way round it.
  local want="${user}:${range%-*}:$((${range#*-} - ${range%-*} + 1))" file
  for file in /etc/subuid /etc/subgid; do
    [[ "$(grep "^${user}:" "${file}")" == "${want}" ]] || die "${file}: ${user} must hold exactly ${want}"
  done

  # Lingering keeps the user's systemd instance — and with it the rootless daemon — up without
  # a login session.
  local uid
  uid="$(id -u "${user}")"
  loginctl enable-linger "${user}"
  for _ in $(seq 1 30); do
    user_has "${user}" -S "/run/user/${uid}/bus" && break
    sleep 1
  done
  user_has "${user}" -S "/run/user/${uid}/bus" || die "${user}'s systemd instance never came up (check user@${uid}.service)"

  if ! user_has "${user}" -f "${home}/.config/systemd/user/docker.service"; then
    as_user "${user}" dockerd-rootless-setuptool.sh install
  fi
  as_user "${user}" systemctl --user enable --now docker.service >/dev/null
  as_user "${user}" env DOCKER_HOST="unix:///run/user/${uid}/docker.sock" \
    docker info --format '  ✓ rootless Docker {{.ServerVersion}} ({{.SecurityOptions}})'
}

# The network half of user ↔ prod: no connection from its processes to a prod container or to an
# address of the host other than loopback (the tailnet one, a bridge's gateway). Matched by user id,
# since a process of the user is one in the host's network; its subordinate ids count too, rootlesskit
# can start one there.
# - One table and one unit per user, its own. Never nftables.service: its stock config flushes the
#   ruleset, Docker's and UFW's with it.
# - Priority mangle, before Docker's address translation in the output hook (-100): after it a published
#   tailnet port already carries the container's address and still leaves by lo.
# - Loopback is allowed by address, not by interface: every address of the host leaves by lo. One port
#   on it is refused first: 4319, where compose.monitoring.yml publishes ClickStack's OTLP tier without
#   a key for host-agent, so nothing here can write telemetry into prod. Another such port needs its own line.
# - No address or bridge is named, so a recreated network or a late tailscale0 needs no reload.
# A process that needs one of these addresses gets its own accept line here: that address, one port.
# The unit has no ExecStop: a restart replaces the table in one transaction, with no open moment.
# ensure_user_net <user> <subid-range> <table> <unit name> <unit description> <writing script>
ensure_user_net() {
  local user="$1" range="$2" table="$3" name="$4" description="$5" writer="$6"
  local rules="/etc/${name}.nft" unit="/etc/systemd/system/${name}.service" uid staged unit_body
  uid="$(id -u "${user}")"
  staged="$(mktemp)"
  cat >"${staged}" <<EOF
# Written by scripts/${writer} (vps repo), loaded by ${name}.service.
table inet ${table}
delete table inet ${table}
table inet ${table} {
  chain output {
    type filter hook output priority mangle; policy accept;
    meta skuid { ${uid}, ${range} } jump job
  }
  chain job {
    ip daddr 127.0.0.0/8 tcp dport 4319 goto refuse
    ip daddr 127.0.0.0/8 accept
    ip6 daddr ::1 accept
    meta oifkind "bridge" goto refuse
    fib daddr type local goto refuse
  }
  chain refuse {
    meta l4proto tcp counter reject with tcp reset
    counter reject with icmpx type admin-prohibited
  }
}
EOF
  nft -c -f "${staged}" || die "nft refuses the network rules of ${user} (${staged})"
  cmp -s "${staged}" "${rules}" || install -o root -g root -m 0644 "${staged}" "${rules}"
  rm -f "${staged}"
  # Before systemd-user-sessions: the user's systemd instance (rootless Docker) and the runners, which
  # wait for it, start after the rule. Ordering only: with Requires= a restart here would kill jobs.
  unit_body="$(printf '[Unit]\nDescription=%s\nBefore=systemd-user-sessions.service\n\n[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/usr/sbin/nft -f %s\n\n[Install]\nWantedBy=multi-user.target' "${description}" "${rules}")"
  if [[ "$(cat "${unit}" 2>/dev/null)" != "${unit_body}" ]]; then
    printf '%s\n' "${unit_body}" >"${unit}"
    systemctl daemon-reload
  fi
  systemctl enable --quiet "${name}.service"
  systemctl restart "${name}.service"
}
