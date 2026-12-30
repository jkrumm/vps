# Disk budget — the VPS root disk

The root disk is 178 GB and the host runs prod, every private repo's CI and the factory's remote steps. It paged
at 90 % on 2026-11-17 (incident 1842) and at 85 to 87 % on three more days up to 2026-11-21, four rounds of hand
sweeping. Each directory was "bounded", but the bounds added up to the disk. This page is the one table that
cannot: caps that sum under 78 % of the disk, a daily job that measures them, and a signal to the owner of a row
that passes its cap. `scripts/disk-watch.sh` still pushes ntfy `alerts` at 80 % of bytes and 80 % of inodes (the last line, not the plan).
The VPS is discontinued once the home server stands, so this holds the line until then and redesigns nothing.

## Budget

Caps in GiB. `config/disk-budget.json` is the same table as data (fields `id`, `paths`, `owner`, `cap_gib`,
`class`, `enforced_by`, like the mini's); `make check` fails when the caps pass 78 % of 178 GiB (138.8) or this
table and the file disagree. A directory with no row is unbounded: the daily job reports any path over 5 GiB that
no row covers.

| Row | Path | Owner | Class | Cap | Held by |
|-|-|-|-|-|-|
| `containerd` | `/var/lib/containerd` | vps | data | 30 | Prod's image store: live images plus RollHook's 5 tags per app (`ROLLHOOK_IMAGE_KEEP_COUNT`); `cron/docker-prune` 04:30 removes unused images older than 48 h, except RollHook's (`scripts/prune-images.sh`), and caps build cache at 3 GB; at 82 % used the pressure reclaim shortens that to 12 h. |
| `docker` | `/var/lib/docker` | vps | data | 13 | Volumes are data and never pruned: ClickHouse 30 d TTL (7 d system logs), RollHook 5 tags per repo, the databases. |
| `runner-docker` | `/home/gh-runner/.local` | vps | build | 12 | The runners' rootless daemon: images and volumes pruned daily 04:35, build cache capped at **3 GB** (was 6 until issue 2849). Volumes labelled `vps.prune.keep` (a job's own cache) survive that prune; together they are held to 6 GiB, largest dropped first (`scripts/gh-runner-clean.sh` 04:40). Peak is the day's churn plus the cap plus the kept volumes. |
| `runners` | `/home/gh-runner/runners` | vps | build | 7 | One checkout per runner and repo (`actions/checkout` replaces it) and each runner's own Bun binary (`home/.bun/bin`, about 90 MB each); `scripts/gh-runner-clean.sh` 04:40 drops self-update leftovers (1.3 GB per runner and update) and `_diag` logs older than 7 days. The job HOMEs' `home/cache` is the next row and not counted here. |
| `runner-cache` | `/home/gh-runner/runners/*/home/cache` | weatherorb | build | 11 | weatherorb's cargo home and target, one per runner and toolchain. Its core job wipes the target once the cache reaches 11 whole GiB (`CORE_CACHE_LIMIT_GIB=10`, checked before each run); `scripts/gh-runner-clean.sh` 04:40 drops superseded toolchains. |
| `runner-tools` | `/home/gh-runner/{.bun,.cache,.npm,.docker}` | vps | cache | 6 | Keyed by lockfile contents. While no `Runner.Worker` process runs, `scripts/gh-runner-clean.sh` 04:40 drops bun cache entries unchanged for 14 days and `.bun/install/cache/.tmp` leftovers older than a day (10.3 GiB measured 2026-12-24, before it did); a night with a job running skips it. Includes the Playwright browsers (`.cache/ms-playwright`; Playwright drops revisions no checkout uses). |
| `factory-steps` | `~/factory-steps`, and `/home/steps/{factory-steps,.local}` of the step user (`docs/gh-runner.md` → Test steps; their Docker data has no prune yet) | software-factory | cache | 20 | The factory's own step-host trim (`trim.ts`, at most hourly, runs only with no step running). Slot copies whose `.run` is idle 7 days go, or 1 day while the disk is over 75 %; while the folder is over its 30 GiB, copies go least recently used first (one set up in the last 15 min stays). The bun cache stays under 12 GiB: entries idle 14 days go, tightening to 7, 3 and then 1 days while it is over that, and its `.tmp` is cleared after an hour. Bare repos (50 to 140 MB each) stay. The row is 20 GiB, while the factory's trim still allows the folder 30 GiB until its `ROOT_CAP_GIB` follows; nothing is removed while a step runs. |
| `exp` | `~/exp<issue>`, `~/agw<issue>`, `~/<name>-<issue>` | vps | build | 3 | `scripts/exp-sweep.sh` 04:45 (root: containers leave root-owned files): (a letter suffix counts too: `exp2803x`; `<name>-<issue>` takes 4 or 5 digits, a year 20xx excepted) removed once the Issue is closed, kept while the factory says it is open, else removed after 2 idle days (`EXP_DAYS`). |
| `home-other` | `~/{cache,sizing-probe,shutterflow-releases,photo-gallery-dist,vps,backups}` | vps | data | 1 | Small and named; a path that grows past its share gets its own row. |
| `clickstack-snapshots` | `~/clickstack-snapshots` | vps | data | 0 | A snapshot (`make clickstack-snapshot`, about 9.5 GB) is copied off the VPS and deleted here the same day (`docs/clickstack-upgrade.md`); one left over at 05:00 is signalled. A run holds up to two copies for its minutes (about 19 GiB at peak); `make check` sums caps and does not see it. |
| `factory-leads` | `~/factory-leads` | vps | build | 25 | The factory's lead containers: one checkout is 1.8 GB, eight leads need about 20 GiB. The factory removes a finished attempt's checkout; `scripts/factory-leads.sh trim` 04:50 is the backstop (`cron/factory-leads`): checkouts and out repos no container mounts, idle 14 days, their transcripts, and package cache entries idle 14 days. |
| `rest` | everything else | vps | data | 10 | `/usr` 3.5, swap 1.9, `/var` outside the rows 2.9 (journald capped at 1 GB, `config/journald-vps.conf`), `/tmp` 0.7, `/boot`; measured as df used minus the rows above. |
| | **Sum** | | | **138** | 77.5 % of 178 GiB; the line is 138.8. |

## The daily jobs

In `cron/docker-prune`, and the leads' trim in `cron/factory-leads` (`make cron-install`), each logs one line per step:

| Time | Job | Log |
|-|-|-|
| 04:30 | prod daemon: unused images older than 48 h (RollHook's kept), build cache to 3 GB | `~/docker-prune.log` |
| 04:35 | runners' daemon: images, volumes without `vps.prune.keep`, build cache to 3 GB | the gh-runner home's `docker-prune.log` |
| 04:40 | `scripts/gh-runner-clean.sh`: update leftovers, `_diag` logs, old bun cache entries, superseded-toolchain build caches, kept volumes over 6 GiB, pytest leftovers, apt cache | `/var/log/gh-runner-clean.log` |
| 04:45 | `scripts/exp-sweep.sh`: closed Issues' scratch | `/var/log/exp-sweep.log` |
| 04:50 | `scripts/factory-leads.sh trim`: the lead room's idle checkouts, transcripts and cache entries | `~/factory-leads-trim.log` |
| every 15 min | `scripts/disk-pressure.sh`, only at 82 % used or over (below) | `/var/log/disk-pressure.log` |
| 05:00 | `scripts/disk_budget.py`: sum check, measure every row, unknown paths over 5 GiB, one log record per row to ClickStack (`service.name` `disk-budget`), status file `/var/tmp/disk-budget.json` (`send` says whether the records went out), one signal per over-cap owner (refiled every 7 days while over) | `/var/log/disk-budget.log` |

The signal is `factory signal file --repo <owner>` when the factory CLI is on the host; this host has none, so
the job falls back to one ntfy push per owner on `alerts`. `exp-sweep.sh` asks the factory about an Issue the
same way and falls back to the idle rule; it takes `--closed <n>...` for a caller that knows. Both are filed
as signals to software-factory (a read path from this host) and dotfiles (pass the closed ids over ssh).

## Measured

- 2026-11-17 (issue 2033): 145 GB used, 86 % → 111 GB after manual runs; rootless Docker 28 → 5 GB (18 GB of cache), runners 16 → 5.6 GB.
- 2026-11-20 (issues 2627, 2637, 2676): 147 GB, 86 to 87 %; weatherorb's cargo cache 27 GB (3 runners × 8 GB + stale toolchains), `~/orb-capture` 17 GB, `~/factory-steps` 16 GB, `~/exp*` 13 to 24 GB, containerd 28 GB, runners' Docker 14 GB, volumes 12 GB.
- 2026-11-21 (issue 2849): 140 GB used, 82 %, 31 GB free. `/home/gh-runner` 47 GB (Docker 19, cache 19, runners 5.6), `/var/lib` 43 (containerd 30, docker 12), `~/orb-capture` 21, `~/factory-steps` 17, `~/exp*` 7. Over their caps that day: `runner-docker`, `runner-cache`, `factory-steps`, `orb-capture`.
- 2026-11-22 (issue 2895): `~/orb-capture` about 20 GiB (mosmix 10.2, wis2 5.5, truth 2.6: 18.3 named, the rest unlisted). The prune started that day; its 7-day steady state is about 15 GiB, so the row is 16 (was 12).
- 2026-12-03 (issue 4651): weatherorb's capture and CI retired; `~/orb-capture` (25 GB on disk) archived to object storage (`docs/object-storage.md`) and deleted, its runner cache (27 GB) deleted. 149 GB used, 82 % → 89 GB, 49 %. The rows `runner-cache` and `orb-capture` are gone.

- 2026-12-22 (issue 9424): weatherorb's CI came back on 2026-12-21 with three runners, whose cargo caches under each runner's job HOME (11 + 7 + 7 GiB, in the `runners` row) took the disk to 86 %. One runner now; the superseded-toolchain sweep is back in `gh-runner-clean.sh`.
- 2026-12-22 (issue 9317): the remaining cache measured 11 GiB and has its own row, `runner-cache`; `~/orb-sites` and `~/orb-corpus` were archived to the HomeLab and deleted.

## Between the daily runs

The caps describe what the daily runs leave; a busy day adds on top. 2026-11-30 (issue 3897): 69 % after the
04:30 runs, 88 % by 21:00, about +9 GiB prod images and cache, +8 runners' Docker, +5.5 `factory-steps` and +7
`exp` (the budget's reads at 05:02 and 21:08), and the 85 % alert paged. `scripts/disk-pressure.sh` (cron, every
15 min, root) does nothing below 82 % used. At or over, it drops only what can be pulled or rebuilt:

- prod daemon: build cache to 3 GB, unused images created over 12 h ago, RollHook's kept (`scripts/prune-images.sh`);
- runners' daemon: containers created over 24 h ago (a job's default limit is 6 h; two hung shutterflow test
  containers had lived 13 days and pinned a 4.6 GB volume), build cache to 3 GB. A buildx builder stays, and
  so do the images and volumes until 04:35: a job in flight may be about to use them.

One block per acting run in `/var/log/disk-pressure.log`. It never touches a prod volume or container.

## Why a size cap, not an age filter

`docker builder prune --filter until=…` matches nothing on this engine (Docker 29.9, containerd image store,
buildkit 0.34): the daily 48 h prune of the runners reclaimed 0 B while 162 records last used four weeks earlier
stayed (18 GB). The same flag on `docker buildx prune` also does nothing; plain `prune -a` and `--max-used-space`
do. Without `-a` only dangling records are touched. The per-day `docker image prune` / `volume prune` calls are
unaffected.

## Inodes

Files and directories have their own budget. `scripts/disk-watch.sh` (cron, every 15 min) pushes ntfy `alerts` once `/` uses **80 %** of its inodes (`DISK_WARN_INODE_PCT`), at most every 6 h while it stays over. Its state is `/var/tmp/disk-watch-inodes.state`, apart from the byte alert's. Measured 2026-12-11 (issue_6928): 86 % of inodes (10.1 M of 11.8 M) at 74 % of bytes. The node_modules copies and the bun cache in `factory-steps` create and delete hundreds of thousands of small files. The rows above budget bytes only; per-row inode counts are not measured yet.

## When the alert fires

`df -h /`, then `cat /var/tmp/disk-budget.json` (last night's rows with measured and cap) and
`sudo python3 -I ~/vps/scripts/disk_budget.py --dry` for a fresh read. A row over its cap names its owner and what
should have held it. For a path no row covers: `sudo du -xh --max-depth=1 /home/gh-runner /var/lib /home/jkrumm | sort -h | tail`,
then add the row. The runners' daemon is reached via `sudo -iu gh-runner` (`docs/gh-runner.md`).
