#!/usr/bin/env bash
# Feeds fixture paths through the awk program behind DEPLOY_AFFECTED (scripts/deploy-affected.awk).
set -u
awk_file="$(dirname "$0")/deploy-affected.awk"
fail=0

check() { # path expected-output ("" for none)
  got=$(printf '%s\n' "$1" | awk -f "$awk_file")
  if [ "$got" != "$2" ]; then echo "✗ $1 → '$got' (want '$2')" >&2; fail=1; fi
}

check apps/fpp/compose.yml fpp
check apps/fpp/fail2ban/x fail2ban
check traefik/traefik.yml traefik-conf
check traefik/dynamic/x traefik-dynamic
check clickstack/x clickstack-conf
check observability/x hyperdx
check agent/config/host.yaml host-agent-conf
check agent/Dockerfile monitoring
check agent/manifest.yaml monitoring
check agent/patch-exporter.sh monitoring
check cron/pg-backup cron
check scripts/factory-leads.sh factory-leads
check scripts/test_factory_leads.sh ""
check cron/x.env.tpl ""
check compose.networking.yml networking
check compose.infra.yml infra
check compose.monitoring.yml monitoring
check README.md ""
check apps/fpp/.rollhook.lock ""

[ "$fail" -eq 0 ] && echo "OK: deploy mapping"
exit "$fail"
