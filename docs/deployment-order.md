# Deployment order (fresh server)

The one checklist for a rebuild.

**Before:** order a VPS (Ubuntu 24.04, public IPv4) and add your SSH public key for root in the
hosting panel. Then, as root:

```bash
git clone https://github.com/jkrumm/vps /home/jkrumm/vps
bash /home/jkrumm/vps/scripts/setup.sh
```

`setup.sh` creates user `jkrumm`, writes the SSH hardening, applies sysctl, sets up UFW, installs Docker
and the tools (AWS CLI, 1Password CLI, Tailscale), creates the external Docker networks, installs the
journal size cap, every cron file and the MariaDB fail2ban jail. Re-running it leaves ufw alone
(`UFW_RESET=1` forces a reset).

1. Join the tailnet (complete the browser auth):

   ```bash
   sudo tailscale up --ssh --advertise-tags=tag:vps
   sudo tailscale set --snat-subnet-routes=false   # keep tailnet source IPs on forwarded traffic
   ```

   Both are load-bearing. The tailnet ACL grants by `tag:vps`, so without the tag those grants do not apply
   and connections time out. With SNAT on (the default), tailnet traffic DNAT-ed into a container arrives as
   the Docker bridge gateway (`172.x.0.1`): the read-only telemetry user `argo_ro`, limited to
   `100.64.0.0/10`, is refused, and so is any Traefik `ipAllowList` on that range. The VPS advertises no
   subnet routes, so nothing needs the SNAT.

   `--ssh` turns on Tailscale SSH (identity-based, no keys); the `authorized_keys` that `setup.sh` writes
   are only for this bootstrap. Add the server to your local `~/.ssh/config` (`Host vps`,
   `HostName <tailscale-ip>`, `User jkrumm`; the SSH agent comes from 1Password's `IdentityAgent`).
2. Apply the SSH hardening: `sudo systemctl restart ssh`. **Keep this session open** and open a second one
   over Tailscale (`ssh vps`) before you close it. Never bind sshd to the Tailscale IP (`AGENTS.md` →
   Quick Reference).
3. Store the output of `tailscale ip -4` in the `VPS_TAILSCALE_IP` field of this repo's 1Password config item
   (`op://vps/config`) and of HomeLab's (`op://homelab/config`), before `networking-up`. A stale address binds
   without an error (`ip_nonlocal_bind`), so the tailnet ports would listen where nobody can reach them.
4. Create `/etc/vps/op.env` (one line `OP_SERVICE_ACCOUNT_TOKEN=<token>`, `chown jkrumm:jkrumm`,
   `chmod 600`): the cron jobs source it, and `setup.sh` prints the commands and keeps its mode. For
   interactive use also `export` the token in jkrumm's `~/.bashrc`, then
   `source ~/.bashrc && op vault list` (must show `vps` and `common`). All secrets are already in those two
   vaults (`README.md` → Secrets), the tunnel token too (`vps/cloudflare-tunnel/TOKEN`, read by `.env.tpl`).
5. `sudo ufw status verbose` (or `make firewall`) → default deny incoming, only `tailscale0` allowed in.
   Docker binds published ports to the Tailscale address; `setup.sh` sets `net.ipv4.ip_nonlocal_bind = 1`
   so that bind does not depend on `tailscale0` being up first.
6. `cd ~/vps && make networking-up` → wait for Traefik to issue the `*.${DOMAIN}` cert via DNS-01
   (1–2 min, `docker logs traefik | grep -i acme`).
7. `make fpp-cert-sync` → extracts the wildcard cert into `apps/fpp/certs/` (MariaDB TLS).
8. `make infra-up` → Postgres up (it must run before pg-apply). Then `make pg-apply` from the mini → Postgres
   roles, schemas and grants, then `make pg-restart` on the server (loads statement statistics; on a server
   that holds data, `make backup` first). After a DR restore run `pg-apply` again (roles/globals are not in
   the dump), then `make pg-ro-grants`.
9. `make monitoring-up` → Umami needs its Postgres role and schema from pg-apply.
10. `mkdir -p /home/jkrumm/photo-gallery-dist` and put at least an `index.html` in it (the content is
    rsynced from the laptop by the `photo-flow` CLI), so the photo-gallery healthcheck passes.
11. Give RollHook its first images: a `docker push` to it loads an image into this host's Docker, nothing
    pulls one, and a fresh server has none.
    - Mint the push token on the server
      (`docker exec rollhook rollhook token create --scope push --name vps-push`) and store it in
      `op://vps/rollhook/PUSH_TOKEN`; an old token died with the old server.
    - On the VPS: `make fpp-env email-gateway-env` (RollHook's deploys do not go through `op run`).
    - On the machine that builds: `docker login rollhook.<DOMAIN> -u rollhook` with that token, then build
      and `docker push` `:latest` of `email-gateway`, `fpp-server`, `fpp-analytics` and
      `fpp-analytics-updater` (the compose headers and the app repos' CI say what to build).
12. `make up` → idempotent re-run of the full stack: networking, infra, monitoring, fpp, email-gateway,
    photo-gallery, imgproxy. weatherorb, shutterflow, basalt-ui-marketing and basalt-ui-draw are not in it:
    `make weatherorb-up`; `make shutterflow-env` and `make basalt-ui-draw-env` (basalt-ui-marketing has no
    secrets), push each app's first image as in step 11, then `make <app>-up`. `make ps` shows what runs.
13. `make fpp-mariadb-setup` → provision the MariaDB fpp user and grants.
14. `make cron-env-seed` → materialise `/etc/vps/*.env` for the cron jobs from 1Password
    (`make cron-install` re-installs `cron/*` into `/etc/cron.d` later).
15. Cloudflare tunnel ingress and DNS, with the `/cloudflare` skill (it calls the API through
    `ssh vps "op run --env-file=.env.tpl --"`, so the token never leaves 1Password):
    - Wildcard ingress `*.DOMAIN → https://traefik:443`, once. It only matches hosts whose DNS already
      points at this tunnel; other subdomains on other tunnels are unaffected.
    - Apex and other-zone hosts each need their own ingress entry (`DOMAIN`, `basalt-ui.com`, …): the
      wildcard does not match them.
    - One DNS record per app subdomain (CNAME → tunnel).
    - DNS-only A record `db.free-planning-poker.com` → VPS public IP (grey cloud, **not** proxied:
      Cloudflare cannot proxy MySQL).
16. `make factory-leads` → the room for the factory's lead containers: its walled network, capped slice,
    folders, herdr-core and the boot unit that restores the walls.
17. `sudo reboot` → the kernel is updated and all containers come back by themselves.

**Note:** the provider has no panel firewall. UFW (deny inbound, allow `tailscale0`) is enough for
everything except MariaDB. **Docker bypasses UFW for published ports**, so TCP 33306 is publicly reachable
as soon as `make fpp-up` runs; no firewall change is needed. fail2ban bans auth-failure source IPs on the
`DOCKER-USER` chain (rationale and mitigations: `apps/fpp/AGENTS.md`).
