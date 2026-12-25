# Deployment order (fresh server)

```bash
git clone https://github.com/jkrumm/vps /home/jkrumm/vps
bash /home/jkrumm/vps/scripts/setup.sh
```

1. `tailscale up` → complete browser auth → note Tailscale IP
2. Create `/etc/vps/op.env` (one line `OP_SERVICE_ACCOUNT_TOKEN=<token>`, `chown jkrumm:jkrumm`, `chmod 600`) — cron jobs source it, `setup.sh` prints the commands and keeps its mode. Also add the token to `~/.bashrc` for interactive use → `source ~/.bashrc && op vault list`. Re-running `setup.sh` leaves ufw alone (`UFW_RESET=1` forces a reset)
3. Docker binds published ports to the Tailscale address. `setup.sh` sets `net.ipv4.ip_nonlocal_bind = 1` so that bind does not depend on `tailscale0` being up first (no unit ordering guarantees it).
4. `ufw status verbose` → default deny incoming, only `tailscale0` allowed in (sshd stays on all interfaces — never rebind it)
5. `tailscale set --ssh --accept-risk=lose-ssh` → enables SSH badge in Tailscale admin
6. Tunnel token already in 1Password (`vps/cloudflare-tunnel/TOKEN`)
7. `cd ~/vps && make networking-up` → wait for Traefik to issue `*.${DOMAIN}` cert (1–2 min, check `docker logs traefik | grep -i acme`)
8. `make fpp-cert-sync` → extracts wildcard cert into `apps/fpp/certs/`
9. `make infra-up` → Postgres up (must run before pg-apply). Then `make pg-apply` from the mini → Postgres roles, schemas and grants, then `make pg-restart` on the server (loads statement statistics; on a server that holds data, `make backup` first). After a DR restore run `pg-apply` again (roles/globals are not in the dump), then `make pg-ro-grants`
10. `make monitoring-up` → Umami needs its Postgres role and schema from pg-apply. Then `make up` → idempotent re-run of the full stack: networking, infra, monitoring, fpp, email-gateway, photo-gallery, imgproxy (re-runs networking-up too). weatherorb, shutterflow, basalt-ui-marketing and basalt-ui-draw are not in it: `make weatherorb-up`; materialise each of the others' `.env` (`<app>-env`), push its first `:latest` image (its compose header, or its repo's CI, says what to build), then `make <app>-up`
11. `make fpp-mariadb-setup` → provision MariaDB fpp user + grants
12. `make cron-env-seed` → materialize /etc/vps/*.env for cron jobs from 1Password (`make cron-install` re-installs `cron/*` into `/etc/cron.d` later)
13. Add DNS-only A record `db.free-planning-poker.com` → VPS public IP (grey cloud — not proxied)
14. `reboot` → verify kernel updated, all containers restart automatically

**Note:** the provider has no panel firewall. UFW (deny inbound, allow `tailscale0`) is sufficient for everything except MariaDB. **Docker bypasses UFW for published ports**, so TCP 33306 is publicly reachable as soon as `make fpp-up` runs — no firewall change needed (rationale + mitigations: `apps/fpp/AGENTS.md`).
