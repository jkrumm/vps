# Self-hosted GitHub Actions runners (private repos)

jkrumm's private repos run their GitHub Actions on this host. The account is a personal GitHub
Free account: hosted minutes for private repos (2,000/month) run out mid-month, and every run
then fails before its first job ("recent account payments have failed or your spending limit
needs to be increased"). Self-hosted runner minutes are free and unmetered.

A personal account has **no account-level runners** — GitHub only offers repository,
organization and enterprise scope — so each private repo gets its **own registration** here.
One runner shared by all repos would need the repos in a GitHub organization.

| | |
|-|-|
| Runner per repo | `vps-<repo>` (further instances `vps-<repo>-<n>`), labels `self-hosted`, `Linux`, `X64`, `vps` |
| Workflow | `runs-on: [self-hosted, vps]` |
| User | `gh-runner` (system user, no password, not in `docker`/`sudo`) — shared by all runners |
| Install | `/home/gh-runner/runners/<repo>` (instance n: `<repo>@<n>`) |
| Service | `actions.runner.jkrumm-<repo>.<runner-name>.service` (systemd, runs as `gh-runner`) |
| Watchdog | `gh-runner-watchdog.timer` (every 5 min) restarts a runner stuck in reconnect back-off, pushes for an enabled one that is failed, inactive or restarting over and over |
| CPU priority | all runner services run in `ghrunner.slice` (`CPUWeight=20`, no cap; `system.slice` with prod is 100) |
| Job `HOME` | `<install>/home`, one per runner: its own `~/.bun/bin`, shared tool caches (Job HOME below) |
| `/tmp` | private per runner service (`PrivateTmp=yes`, below) |
| Docker | one rootless daemon in `gh-runner`'s user systemd (`systemctl --user` + linger) |
| Network | `gh-runner-net.service`: loopback (not `:4319`) and the internet, no prod container and no other host address (Security model) |
| PostgreSQL | 16 server binaries in `/usr/lib/postgresql/16/bin`, no cluster and no server on the host |
| Code | `scripts/setup-gh-runner.sh`, `scripts/gh-runner-sync.sh`, `scripts/gh-runner-watchdog.sh`, `make gh-runner-{setup,remove,sync}` |
| Disk hygiene | `cron/docker-prune` (daily 04:35: unused images and job volumes of the rootless daemon; a job keeps a cache volume with `docker volume create --label vps.prune.keep=true <name>` before first use, all such together held to 6 GiB, build cache capped at 3 GB; `scripts/gh-runner-clean.sh` 04:40: runner self-update leftovers, the build caches of a superseded toolchain, `_diag` logs older than 7 days and, with no job running, bun cache entries unchanged for 14 days; at 82 % disk use `scripts/disk-pressure.sh` also removes containers older than 24 h). Per-directory bounds: `docs/disk.md` |

Each runner takes one job at a time, so a repo's parallel jobs queue behind each other. A repo
with several jobs per push gets more instances: the count lives in `instances()` in
`scripts/gh-runner-sync.sh` (0 keeps a repo off this host). weatherorb has one while the project is
paused: each of its runners holds up to ~10 GiB of build cache under its job HOME, and three filled
the disk past the 85 % alert (2026-12-22). The cache's cap and budget row: `docs/disk.md`
(`runner-cache`). A repo with more than one instance needs a
`concurrency:` group on its deploy workflows, or two quick pushes can deploy out of order.

One core here is ~3.5× slower than a hosted runner's (2.0 GHz Skylake-SP; weatherorb's pytest:
2m13s hosted, 8m46s here), but there are 12 of them — CPU-bound test suites should run in
parallel (e.g. `pytest -n auto` with pytest-xdist).

## Job HOME

Every runner's `.env` sets `HOME` to `<install>/home`. `oven-sh/setup-bun` always installs to
`$HOME/.bun/bin`, so under one shared home two jobs with different Bun pins rewrote the same binary
while the other ran it (`spawn ETXTBSY`, 2026-12-08). Only the Bun binary is private (about 90 MB
per runner): `.cache`, `.config`, `.docker`, `.local`, `.npm` and `.bun/install` are symlinks to
`gh-runner`'s home, so package caches and Playwright browsers stay shared. A tool that writes
another file or directory under `~` (`.gitconfig`, `.npmrc`) gets one per runner: add it to `ensure_job_home` in
`scripts/setup-gh-runner.sh` if it is a cache worth sharing. A workflow must use `$HOME`, never
`/home/gh-runner`.

## A /tmp per runner

The host has no Node, so Bun stands in: it links `node` at `/tmp/bun-node-<revision>/node` (path
hardcoded, `TMPDIR` does not move it) and unlinks and re-links it whenever the link names another
binary. With one `/tmp`, parallel jobs of two runners on the same Bun revision swapped that link and
an `env node` in the gap failed with `No such file or directory` (argo, 2026-12-10). Each runner
service therefore has `PrivateTmp=yes` (the setup's drop-in; `/var/tmp` is private too). A shared
Node on the host was not taken: `bun --bun` links into `/tmp` anyway.

**A job must not bind-mount a `/tmp` path into a container.** The rootless daemon is outside the
runner's namespace and would mount the host's `/tmp` of that name, empty. Use `$RUNNER_TEMP` or the
workspace. The private directory lives under the host's `/tmp/systemd-private-*`, is emptied when the
service restarts, and ages out like the rest of `/tmp` (30 days).

## CI yields to prod

CI saturates this host for hours (load 19 to 27 on 12 cores on 2026-11-17, mostly `pytest -n auto` from several weatherorb runners at once). Capping runner concurrency would idle cores that prod does not need, so there is no cap: the runners (and every job process they start) sit in `ghrunner.slice` with `CPUWeight=20`. An idle host is all CI's; under contention prod gets at least 100/120 of the CPU. `CI_CPU_WEIGHT` in `scripts/setup-gh-runner.sh` sets it, `make gh-runner-reapply` applies it. Load average is therefore no signal of harm and has no alert (`docs/observability.md` → Infra alerts). Image builds and job `services:` containers run in the rootless daemon under the user's systemd instance, in `user.slice`, which `scripts/setup-step-user.sh` also sets to `CPUWeight=20` (system.slice 100): they, the test steps' containers and ssh sessions yield to prod too. If CI itself must go faster or the host stays starved, the next step is moving it off this host, which is the owner's call (the x86_64 build argument below).

## Test steps

Test steps the mini sends to this host have a user of their own, `steps`, set up like the runners'
one (`scripts/lib-rootless-user.sh` builds both) and shared with neither them nor the deploy user:

| | |
|-|-|
| User | `steps` (system user, no password, not in `docker`/`sudo`), home `/home/steps` (`0750`) |
| Login | the tailnet SSH identity, `ssh steps@vps`; no key |
| Docker | a rootless daemon of its own, subordinate ids `300000-365535` |
| Network | `steps-net.service` (table `inet steps`): the runners' rule, for this user's ids |
| CPU | `user.slice` at `CPUWeight=20` (CI yields to prod above) |
| Disk | budget row `factory-steps` (`docs/disk.md`) |
| Code | `scripts/setup-step-user.sh`, `make step-user-{setup,remove}` |

In a bind mount, a file belongs to `steps` outside only when the container writes it as `0:0`, which
under rootless Docker is the user itself. Another `--user` maps to a subordinate id. PostgreSQL's
`initdb` refuses `0:0` (root inside the container), so no `--user` both writes the step folder and
starts a cluster. Nothing sends steps here yet, and nothing may until that is settled.

## Why the VPS

Deploy jobs build the images RollHook runs on this host. The VPS is x86_64 like those images;
the mini is arm64 and would build them under emulation. The build load (a few image builds a
week) fits in the headroom next to prod.

## Security model

- **Private repos only.** Never register a runner on a public repo — a fork PR would run
  arbitrary code on the prod host. `setup-gh-runner.sh` refuses a repo the GitHub API reports as
  public; `gh-runner-sync.sh` registers only private repos and exits non-zero when a public repo
  still has a `vps-*` runner (a repo that went public after registration). It removes nothing; see
  Remove a repo.
- **No prod Docker.** `gh-runner` is not in the `docker` group (membership is root-equivalent:
  every container and every injected secret). Jobs build against its rootless daemon; each
  runner's `.env` (loaded by the runner into every job) sets `DOCKER_HOST` to that socket. The
  setup script removes any `docker` or `sudo` membership on every run.
- **No Docker API through a socket proxy.** The four socket-proxy networks have no address on the
  host; a proxy answers only the containers on its own network (`docs/networks.md`).
- **No connection to prod's networks.** A job is a process in the host's network, so `gh-runner-net.service`
  loads an nftables table of its own (`ensure_runner_net` in `scripts/setup-gh-runner.sh`) that
  refuses `gh-runner` and its subordinate ids every container on the prod daemon's networks and every
  address of the host except loopback, the tailnet one included. On loopback it refuses one port,
  `4319`: ClickStack's OTLP tier without a key, published there for `host-agent`. The rest of loopback
  and the internet stay open: a job reaches a prod app the way everyone does, through its public URL.
  The job's own rootless containers talk to each other as before; toward the host they are held to the
  same rule. A job that needs one of the refused addresses gets its own accept line in that function:
  one address, one port. Off in an emergency, until the next boot, setup or unit restart:
  `sudo nft delete table inet gh_runner`.
- **No prod secrets.** The deploy user's home is `0750` and not world-traversable (re-asserted by
  the script), so the op-injected `apps/*/.env` files are unreadable; `/etc/vps/*.env` are root
  `0600`. A job holds only what its workflow gives it (e.g. the GitHub OIDC token RollHook
  verifies).
- **Root runs nothing from `gh-runner`'s home.** Jobs can write every file there, so
  `setup-gh-runner.sh` tests, reads and writes it as `gh-runner` only, writes the systemd unit
  itself (never `svc.sh`) and runs `installdependencies.sh` from its own copy of the verified
  tarball.
- **Shared between repos.** All runners share `gh-runner` and its daemon, so a job in one repo
  can see another repo's workspace and build cache. Acceptable: one owner, and the boundary that
  matters is runner ↔ prod. Unlike a hosted VM, nothing is wiped between jobs — workflows must
  not leave secrets on disk.
- The runners self-update. `RUNNER_VERSION` in the script only pins first install; GitHub stops
  sending jobs to a runner more than ~30 days behind the latest release.

## Add a repo

From any machine with an authenticated `gh` (the VPS has none) — the token is short-lived and
goes over stdin:

```bash
R=jkrumm/<repo>
gh api -X POST repos/$R/actions/runners/registration-token --jq .token \
  | ssh vps "cd ~/vps && make gh-runner-setup ENV=prod REPO=$R"
```

For a further instance, add `N=<n>` to `make gh-runner-setup` (and later to `make
gh-runner-remove`). Or, for every private repo with workflows
— its first runner plus the instances `instances()` asks for:

```bash
make gh-runner-sync DRY_RUN=1   # preview
make gh-runner-sync             # registers what is missing, then re-applies setup to all
```

Then switch the repo's workflows to `runs-on: [self-hosted, vps]` and give jobs a
`timeout-minutes` (a hung job holds one of that repo's runners until it times out). The job steps must not assume
the hosted image's preinstalled tools: install them per job (`oven-sh/setup-bun`,
`astral-sh/setup-uv`, …). The host has `git`, `curl`, `unzip`, `docker` (rootless) and `libatomic1` (the prebuilt Node binaries that
pyright-python or `setup-node` fetch need it) and the libraries headless Chromium and WebKit need (Browser tests below) — no rustup, Node or Python toolchains. Tool caches persist in `gh-runner`'s home between jobs (Job HOME above), so
`actions/cache`-backed options (`setup-uv`'s `enable-cache`, `setup-node`'s `cache`) only add an
upload/download round trip here.

Job `services:` containers work (verified: Postgres on a published port, reached from the
host). Publish them on loopback with a dynamic port — `ports: ["127.0.0.1::5432"]`, then
`${{ job.services.<name>.ports['5432'] }}` — because runners of several repos share this host
and a fixed port collides. No privileged containers (rootless).

### PostgreSQL server binaries

The host carries the PostgreSQL 16 server binaries (`initdb`, `pg_ctl` in `/usr/lib/postgresql/16/bin`,
from the Ubuntu archive; `ensure_postgres_server` in `scripts/setup-gh-runner.sh`) for a job that
starts its own private cluster, as basalt-server's `startTestDatabase` does. No cluster is created
and no server runs (`create_main_cluster = false`). The directory is not on `PATH`: a job calls the
binaries by their full path unless its test kit looks there itself. The socket directory
`/var/run/postgresql` is not writable for `gh-runner`, so a job's cluster listens on loopback with
`unix_socket_directories=''` (or a directory of its own), on a port it picks free. Run them with
`LC_ALL=C`, as that test kit does: a runner takes `LANG` from the shell that registered it, and
`initdb` fails on one the host has not generated (`en_US.UTF-8`). A job that needs a database server
still uses `services:` containers.

### Browser tests (Playwright Chromium and WebKit)

The host carries the system libraries headless Chromium and WebKit link against
(`ensure_browser_libs` in `scripts/setup-gh-runner.sh`). The browser itself comes with the job, in the version the repo
pins, and stays cached in `gh-runner`'s `~/.cache/ms-playwright`:

```yaml
- run: bunx playwright install --only-shell chromium webkit # or: npx playwright install …
- run: bunx playwright test
```

- Never `--with-deps` or `playwright install-deps`: both call `sudo`, which the job does not have.
- `--only-shell` downloads the headless shell alone, which is what a headless run launches. Drop it
  for `channel: 'chromium'` (the new headless mode).
- Headless Chromium and WebKit only: Firefox and headed runs (Xvfb) have no libraries here.
- WebKit's libraries (GStreamer, FFmpeg, GTK 4) cost about 340 MB of host disk.
- Linux WebKit is Safari's engine, not Safari on iOS: a macOS or device run still differs.
- Leave `chromiumSandbox` off (Playwright's default): Ubuntu 24.04's AppArmor refuses the user
  namespace the sandbox needs.
- Runners of all repos share the host's network: a `webServer` on a fixed port fails when another
  repo's job holds that port. Take a port nothing else here uses, or choose a free one per job.
- Fonts are the host's few, so screenshot baselines from a Mac or a hosted runner do not match.
- A Playwright upgrade that needs a new library fails at launch with the missing file's name: add
  the package to `ensure_browser_libs` and re-apply (below).

The other way, a job `container:` from Playwright's image, was not taken: the image has to match
each repo's Playwright version, and the daily prune would pull some 2 GB again every day.

After a change to `scripts/setup-gh-runner.sh` (or the watchdog), re-apply it to every installed
runner — `make gh-runner-sync` ends with this, or on its own (no token needed). A runner restarts only
if its config is newer than the running service; one with a job in flight is left running, reported,
and the run exits non-zero, so run it again when idle:

```bash
ssh vps "cd ~/vps && git pull --ff-only && make gh-runner-reapply ENV=prod"
```

Setup is idempotent: on a registered runner it re-asserts the user, rootless Docker, `.env`,
network rule, CPU slice, drop-in and service, ignores the token, and only restarts the service when something it reads
changed. To re-register (e.g. after the runner was deleted
in GitHub's UI), run `make gh-runner-remove` first — `config.sh --replace` then takes over the
name.

## Remove a repo

```bash
R=jkrumm/<repo>
gh api -X POST repos/$R/actions/runners/remove-token --jq .token \
  | ssh vps "cd ~/vps && make gh-runner-remove ENV=prod REPO=$R"   # N=<n> for an instance
```

Unregisters the runner and removes its systemd unit, drop-in and directory. A repo that went
public while it had a runner is reported by `make gh-runner-sync` (see Security model); remove
each instance with the commands above (`N=<n>`).

The user and the rootless daemon stay for the other repos; to purge them after the last runner is
gone:

```bash
sudo loginctl disable-linger gh-runner
sudo systemctl disable --now gh-runner-net.service   # its rule matches a user id the host may reuse
sudo rm /etc/systemd/system/gh-runner-net.service /etc/gh-runner-net.nft
sudo nft delete table inet gh_runner
sudo userdel -r gh-runner      # also drops ~/.local/share/docker (build cache, images)
sudo sed -i '/^gh-runner:/d' /etc/subuid /etc/subgid
```

## Operate

```bash
gh api repos/jkrumm/<repo>/actions/runners --jq '.runners[] | {name, status, busy}'
ssh vps 'systemctl list-units "actions.runner.*"'
ssh vps 'sudo journalctl -u actions.runner.jkrumm-<repo>.vps-<repo>.service -n 100'
# Rootless Docker disk usage:
ssh vps 'sudo -iu gh-runner env XDG_RUNTIME_DIR=/run/user/$(id -u gh-runner) \
  DOCKER_HOST=unix:///run/user/$(id -u gh-runner)/docker.sock docker system df'
```

After a network outage the listener backs off up to ~3 h between broker retries (seen
2026-10-14, when the VPS could not reach `broker.actions.githubusercontent.com` for ~30 min
through a peering fault). `gh-runner-watchdog.timer` handles that: a runner whose last state line
is a `Runner connect error` older than 10 min, with no job running, is restarted once
`https://broker.actions.githubusercontent.com/health` answers 200. What it did:
`sudo journalctl -u gh-runner-watchdog -n 50`.
It also reports every enabled runner unit that is `failed`, `inactive`, or `activating` at two runs in a row (a runner that
crashes at every start never reaches systemd's start limit): a push to the ntfy topic `alerts`, at most every
6 h per unit while it stays down; a run that finds it `active` resets that (`DOMAIN` and
`NTFY_TOKEN` from `/etc/vps/disk-watch.env`, `make cron-env-seed`; state in the root-only
`/var/lib/gh-runner-watchdog`). It does not start that unit. A runner stopped on purpose is disabled
(`systemctl disable --now`), or it is reported. Every `make gh-runner-setup` reinstalls it. A
runner process that dies (OOM, crash) is restarted by systemd (`Restart=on-failure` in the
setup's drop-in; the unit itself has none).

A change to `cron/docker-prune` only takes effect after `make cron-install ENV=prod` on
the VPS.
