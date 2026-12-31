-include .env
export

ENV ?= dev

# "On the VPS", defined once: the host that has /etc/vps. ENV does not say where a target
# runs (the mini passes ENV=prod too), so logs, deploy, verify and version key on this.
ON_VPS := $(wildcard /etc/vps)
# gid RollHook's container runs as (it re-runs compose and reads apps/*/.env); see fpp-env
ROLLHOOK_GID ?= 999

# Compose derives volume names as <project>_<name>, project defaulting to this dir.
MARIADB_DEV_VOLUME ?= $(notdir $(CURDIR))_mariadb-dev-data

# Secret injection — TWO injectors, deliberately.
#
# The runner: prefer the `secrets-run` shim wherever it exists (the two Macs), where
# it is a drop-in `op` replacement — on the MacBook it passes through to live
# biometric `op`, on the headless mini it resolves from the age-encrypted offline
# cache. The VPS has no secrets-run and a working `op`, so prod keeps the direct
# call and nothing about prod changes.
#
# A bare `op` is not usable on the mini: with no human to answer its biometric
# prompt it does not fail, it BLOCKS. One `make up` sat wedged for 19 hours
# (2026-08-01 15:16 → 2026-08-02). secrets-run fails closed in a second instead.
#
# The template: prod targets get the full .env.tpl; require-dev targets get
# .env.dev.tpl, which is the ~12 refs the local stack actually needs rather than
# all ~40. That split is what makes the dev stack runnable on the mini at all —
# see the header of .env.dev.tpl for the reasoning behind each line, and
# dotfiles-private/headless.refs for which of them the mini may hold offline.
SECRET_RUNNER = $(shell command -v secrets-run >/dev/null 2>&1 \
	&& echo 'secrets-run run' \
	|| echo 'op run --account tkrumm')

OP_RUN     = $(SECRET_RUNNER) --env-file=.env.tpl --
OP_RUN_DEV = $(SECRET_RUNNER) --env-file=.env.dev.tpl --

# For the handful of targets documented as "works in both envs" (fpp-shell). They must
# follow ENV rather than pick a side: the local containers are created with the DEV-ONLY
# superuser passwords from .env.dev.tpl, so handing them prod's values simply fails to
# authenticate.
ifeq ($(ENV),prod)
OP_RUN_ENV = $(OP_RUN)
else
OP_RUN_ENV = $(OP_RUN_DEV)
endif

# Pin helper for RollHook-managed apps — ONE definition every <app>-up uses.
# RollHook rolls the image, compose files only carry a nonexistent :latest default, so a bare
# `up -d` would pull or roll back to it. Usage inside a recipe:
#   $(PIN_SH); PINS=$$(pin_all SVC:VAR [SVC:VAR ...]) || exit 1; $(OP_RUN) env $$PINS docker compose ... up -d
# pin_all prints " VAR=<image of SVC's container>" per pair (stdout, for `env`) and the progress
# lines on stderr. A service without any container (`docker ps -a`: a stopped one still counts)
# is a genesis start from :latest and contributes nothing; a container whose
# image cannot be read fails the target (return 1 -> `|| exit 1`).
PIN_SH = pin_resolve() { svc=$$1; var=$$2; \
	name=$$(docker ps -a --filter "label=com.docker.compose.service=$$svc" --format '{{.Names}}' | head -1); \
	if [ -z "$$name" ]; then echo "  no $$svc container exists — genesis start from :latest" >&2; return 0; fi; \
	img=$$(docker inspect --format '{{.Config.Image}}' "$$name" 2>/dev/null || echo ""); \
	[ -n "$$img" ] || { echo "  ✗ $$svc container '$$name' exists but its image could not be read — inspect it manually" >&2; return 1; }; \
	echo "  pinning $$svc → $$img" >&2; printf '%s=%s\n' "$$var" "$$img"; }; \
	pin_all() { out=""; for pair in "$$@"; do p=$$(pin_resolve "$${pair%%:*}" "$${pair\#\#*:}") || return 1; out="$$out $$p"; done; echo "$$out"; }

# RollHook holds an exclusive flock on <stack dir>/.rollhook.lock during every rollout of that stack,
# so every <app>-up of a RollHook app holds it across pin and up: `rollhook_lock <stack dir>`, then
# `exec 8<&-` when more follows. A deploy that arrives meanwhile waits and then runs. The up gets
# `8<&-`: a process it leaves behind (op's daemon) must not keep the lock. No lock file = refuse.
ROLLHOOK_WAIT_S ?= 300
ROLLHOOK_LOCK = rollhook_lock() { f=$$1/.rollhook.lock; \
	[ -r "$$f" ] || { echo "  ✗ refusing: $$f is missing or unreadable, RollHook would not wait for this up" >&2; return 1; }; \
	exec 8<"$$f"; flock -n 8 && return 0; echo "  waiting for the RollHook rollout that holds $$f" >&2; \
	flock -w $(ROLLHOOK_WAIT_S) 8 && return 0; \
	echo "  ✗ refusing: $$f is still held after $(ROLLHOOK_WAIT_S) s, nothing was recreated" >&2; return 1; }

.DEFAULT_GOAL := help

.PHONY: help require-prod require-dev weatherorb-up weatherorb-down gh-runner-setup gh-runner-remove gh-runner-reapply gh-runner-sync step-user-setup step-user-remove factory-leads \
        up down networking-up networking-down infra-up infra-down infra-upgrade monitoring-up monitoring-down \
        rollhook-update \
        fpp-up fpp-api-up fpp-down fpp-mariadb-setup fpp-cert-sync fpp-env \
        fpp-backup fpp-mariadb-upgrade fpp-not-frozen fpp-v1-confirm fpp-v1-freeze fpp-v1-thaw fpp-shell fpp-restore-local fpp-sync-from-prod fpp-beta-refresh fpp-apex-dns \
        email-gateway-up email-gateway-down email-gateway-env \
        basalt-ui-draw-up basalt-ui-draw-down basalt-ui-draw-env \
        photo-gallery-up photo-gallery-down \
        imgproxy-up imgproxy-down \
        edge-cache-status edge-cache-apply \
        basalt-ui-marketing-up basalt-ui-marketing-down \
        shutterflow-up shutterflow-down shutterflow-env shutterflow-key-broker-image shutterflow-key-broker-deploy \
        pg-plan pg-apply pg-fresh-build pg-ro-grants pg-restart pg-address dev-db-passwords dev-mariadb-reset cron-env-seed ps backup restore-local pg-sync-schema dev-pg-backup dev-pg-restore-drill dev-pg-health dev-pg-launchd dev-pg-launchd-remove gh-actions-launchd gh-actions-launchd-remove gh-actions-telemetry-run firewall shell-postgres db-counts prune \
        hyperdx-agent-setup hyperdx-dev-bootstrap hyperdx-webhook-setup hyperdx-export hyperdx-apply hyperdx-delete dev-mariadb-up dev-mariadb-down dev-redis-up dev-redis-down clickstack-up clickstack-mounts-check clickstack-down clickstack-restart clickstack-upgrade clickstack-snapshot clickstack-rehearse-restore host-agent-recreate \
        check _check-shell _check-compose _check-standard _check-hyperdx _check-gh-actions _check-registry _check-deploy _check-disk _check-backup _check-leads gen-standard gen-standard-check telemetry-lint findings deploy verify version logs _deploy-affected sql-postgres \
        traefik-sync traefik-recreate clickstack-recreate cron-install fail2ban-install journald-install

## Show this help (default). Adapts to ENV — dims targets not available in the current env.
help:
	@printf "vps — ENV=$(ENV)\n\n"
	@awk -v env="$(ENV)" 'BEGIN { FS = ":"; primary_n = 0; other_n = 0 } \
		/^## / { if (doc == "") doc = substr($$0, 4); next } \
		/^[a-zA-Z][a-zA-Z0-9_-]*:/ { \
			split($$0, parts, ":"); \
			target = parts[1]; \
			prereqs = parts[2]; \
			sub(/[ \t]*;.*/, "", prereqs); \
			if (target == "require-prod" || target == "require-dev") { doc = ""; next } \
			tag = "any"; \
			if (prereqs ~ /require-prod/) tag = "prod"; \
			else if (prereqs ~ /require-dev/) tag = "dev"; \
			if (tag == "any" || tag == env) { \
				primary[primary_n++] = sprintf("  \033[36m%-26s\033[0m %s", target, doc); \
			} else { \
				other[other_n++] = sprintf("  \033[2m%-26s %s\033[0m", target, doc); \
			} \
			doc = ""; next \
		} \
		/^[[:space:]]*$$/ { doc = "" } \
		END { \
			printf "Available now (ENV=%s):\n\n", env; \
			for (i = 0; i < primary_n; i++) print primary[i]; \
			if (other_n > 0) { \
				other_env = (env == "dev") ? "prod" : "dev"; \
				printf "\nRequires ENV=%s:\n\n", other_env; \
				for (i = 0; i < other_n; i++) print other[i]; \
			} \
		}' $(MAKEFILE_LIST)

## Internal env gates — keep prod/dev-only targets from running in the wrong env.
require-prod:
	@[ "$(ENV)" = "prod" ] || { echo "ERROR: target requires ENV=prod (got ENV=$(ENV))"; exit 1; }

require-dev:
	@[ "$(ENV)" = "dev" ] || { echo "ERROR: target requires ENV=dev (got ENV=$(ENV))"; exit 1; }

## All stacks — adapts to ENV (dev: compose.dev.yml, prod: ordered stack sequence)
## Dev: if something is already bound to :6379 (e.g. another project's Valkey),
## skip our valkey service and let apps share the existing one. Same image,
## same protocol, dev data is throwaway — no reason to fight over the port.
up:
ifeq ($(ENV),prod)
	$(MAKE) networking-up
	$(MAKE) infra-up
	$(MAKE) monitoring-up
	$(MAKE) fpp-up
	$(MAKE) email-gateway-up
	$(MAKE) photo-gallery-up
	$(MAKE) imgproxy-up
else
	@if lsof -nP -iTCP:6379 -sTCP:LISTEN >/dev/null 2>&1; then \
		echo "→ Detected existing Redis/Valkey on :6379 — skipping the dev valkey service"; \
		echo "  Apps still connect to localhost:6379 either way."; \
		$(OP_RUN_DEV) docker compose -f compose.dev.yml up -d mariadb; \
	else \
		$(OP_RUN_DEV) docker compose -f compose.dev.yml up -d; \
	fi
endif

down:
ifeq ($(ENV),prod)
	$(MAKE) imgproxy-down
	$(MAKE) photo-gallery-down
	$(MAKE) email-gateway-down
	$(MAKE) fpp-down
	$(MAKE) monitoring-down
	$(MAKE) infra-down
	$(MAKE) networking-down
else
	$(OP_RUN_DEV) docker compose -f compose.dev.yml --profile observability down
endif

## Individual prod stacks — targeted restarts
networking-up:   require-prod traefik-sync ; $(OP_RUN) docker compose -f compose.networking.yml up -d
networking-down: require-prod ; $(OP_RUN) docker compose -f compose.networking.yml down
infra-up:        require-prod ; $(OP_RUN) docker compose -f compose.infra.yml up -d
infra-down:      require-prod ; $(OP_RUN) docker compose -f compose.infra.yml down
# --build: host-agent and host-probe are built from agent/ (BuildKit's cache makes an unchanged build a no-op).
monitoring-up:   require-prod ; $(OP_RUN) docker compose -f compose.monitoring.yml up -d --build
monitoring-down: require-prod ; $(OP_RUN) docker compose -f compose.monitoring.yml down

## Manual image upgrade for the stateful infra containers (Postgres + Valkey).
## Both opt out of Watchtower, so patch releases only land through this target.
## ALWAYS `make backup` first. Same-major only — a major bump is the dump/restore
## procedure in docs/disaster-recovery.md, not this.
## Service-scoped on purpose: a bare `compose up -d` would also churn anything
## else in the file.
infra-upgrade: require-prod
	$(OP_RUN) docker compose -f compose.infra.yml pull postgres valkey
	$(OP_RUN) docker compose -f compose.infra.yml up -d --wait postgres valkey
	@docker exec postgres postgres --version; docker exec redis valkey-server --version | cut -d, -f1

## Pull the newest ghcr.io/jkrumm/rollhook:latest and recreate the container.
## RollHook deploys every other app but cannot deploy itself; Watchtower only
## picks it up at the 04:00 sweep. Use it to take a fresh release immediately.
## Off the VPS (the mini passes ENV=prod too) it forwards there like deploy: the local
## Docker would pull the wrong image. The VPS is the host that has /etc/vps.
## Prints the running version afterwards — the container publishes no host port,
## so the probe goes through `docker exec`.
rollhook-update: require-prod
ifneq ($(wildcard /etc/vps),)
	$(OP_RUN) docker compose -f compose.networking.yml pull rollhook
	$(OP_RUN) docker compose -f compose.networking.yml up -d --wait rollhook
	@echo "  running: $$(docker exec rollhook rollhook health >/dev/null && echo ok || echo '<not answering yet>')"
else
	@ssh vps "cd ~/vps && git pull --ff-only -q && ENV=prod make --no-print-directory rollhook-update"
endif

## FPP stack (MariaDB now; fpp-server + fpp-analytics later) — apps/fpp/compose.yml
## On a fresh server: networking-up first, then fpp-cert-sync, then fpp-up.
## fpp-server / fpp-analytics / the updater are RollHook-managed, so each is recreated alone with
## IMAGE_TAG pinned to the image its running container uses — a bare `up -d` would pull the
## nonexistent :latest (or roll back to it). No container yet = genesis start from :latest.
fpp-up: require-prod
	@if [ -e $(V1_FROZEN_MARKER) ]; then echo "  · v1 is frozen: mariadb and fpp-server left as they are"; \
	else set -x; $(OP_RUN) docker compose -f apps/fpp/compose.yml up -d mariadb; fi
	@$(PIN_SH); $(ROLLHOOK_LOCK); \
	for SVC in $(if $(wildcard $(V1_FROZEN_MARKER)),,fpp-server) fpp-analytics fpp-analytics-updater; do \
	  rollhook_lock apps/fpp || exit 1; \
	  PINS=$$(pin_all $$SVC:IMAGE_TAG) || exit 1; \
	  $(OP_RUN) env $$PINS docker compose -f apps/fpp/compose.yml up -d --no-deps $$SVC 8<&- || exit 1; \
	  exec 8<&-; \
	done
	@$(MAKE) --no-print-directory fpp-api-up
## fpp-api (the v9 beta host) — pins the running image like the three above. Its first image comes
## from the free-planning-poker repo: with no container and no image
## on the host the target says so and exits 0, so `make fpp-up` and `make deploy APP=fpp` do not
## fail before that image exists. Re-run it once the image is there (a container then keeps RollHook
## able to authorize that repo's deploys).
fpp-api-up: require-prod
	@$(ROLLHOOK_LOCK); rollhook_lock apps/fpp || exit 1; \
	$(PIN_SH); PINS=$$(pin_all fpp-api:IMAGE_TAG) || exit 1; \
	if [ -z "$$(echo $$PINS)" ] && ! docker image inspect rollhook.jkrumm.com/fpp-api:latest >/dev/null 2>&1; then \
	  echo "  · fpp-api: no container and no image yet — skipped (first image: free-planning-poker v9-next-deploy; then make fpp-api-up)"; exit 0; \
	fi; \
	$(OP_RUN) env $$PINS docker compose -f apps/fpp/compose.yml up -d --no-deps fpp-api 8<&-
# `down` and an image upgrade recreate the mariadb container, which drops the freeze's option file.
fpp-not-frozen:
	@[ ! -e $(V1_FROZEN_MARKER) ] || { echo "refusing: v1 is frozen ($(V1_FROZEN_MARKER)). make fpp-v1-thaw CONFIRM=yes first"; exit 1; }
fpp-down: require-prod fpp-not-frozen ; $(OP_RUN) docker compose -f apps/fpp/compose.yml down
## Cutover — stop v1's writes (MariaDB read-only across restarts, fpp-server stopped) / restore them.
## Both act on production and refuse without CONFIRM=yes. docs/fpp-api.md.
fpp-v1-confirm:
	@[ "$(CONFIRM)" = "yes" ] || { echo "refusing: this changes v1's writes on production. Re-run with CONFIRM=yes"; exit 1; }
fpp-v1-freeze: require-prod fpp-v1-confirm
	./apps/fpp/scripts/v1-freeze.sh freeze
fpp-v1-thaw: require-prod fpp-v1-confirm
	$(OP_RUN) ./apps/fpp/scripts/v1-freeze.sh thaw
fpp-mariadb-setup: require-prod
	$(OP_RUN) ./apps/fpp/scripts/setup-mariadb.sh
fpp-cert-sync: require-prod
	$(OP_RUN) ./apps/fpp/scripts/cert-sync.sh
## Materialize apps/fpp/.env from apps/fpp/.env.tpl (via `op inject`). Required so
## RollHook's `docker compose up --scale` — which doesn't go through `op run` —
## can resolve ${VAR} interpolations in apps/fpp/compose.yml. Re-run after secret
## rotation. The resulting .env is 0640 owner:ROLLHOOK_GID:
## RollHook re-runs compose as uid/gid 999 and must read it; nobody else may.
fpp-env: require-prod
	op --account tkrumm inject -i apps/fpp/.env.tpl -o apps/fpp/.env -f
	sudo chgrp $(ROLLHOOK_GID) apps/fpp/.env && chmod 640 apps/fpp/.env
	@echo "Wrote apps/fpp/.env (0640 owner:$(ROLLHOOK_GID), gitignored)"
## FPP MariaDB → S3 backup (cron 03:30 in prod; manual via this target).
fpp-backup: require-prod
	$(OP_RUN) ./apps/fpp/scripts/backup-mariadb.sh

## Manual MariaDB image upgrade — opted out of Watchtower like the other stateful
## containers. ALWAYS `make fpp-backup` first. Scoped to the mariadb service so the
## RollHook-managed fpp-server / fpp-analytics containers in the same file are left
## alone — a bare `compose up -d` there would recreate them off `:latest` and undo
## whatever RollHook last deployed.
fpp-mariadb-upgrade: require-prod fpp-not-frozen
	$(OP_RUN) docker compose -f apps/fpp/compose.yml pull mariadb
	$(OP_RUN) docker compose -f apps/fpp/compose.yml up -d --wait mariadb
	@docker exec mariadb mariadbd --version

# NOTE: restoring PROD MariaDB from S3 has NO make target by design — it overwrites
# production. It is a gated, human-only DR tool: apps/fpp/scripts/restore-mariadb.sh
# (see docs/disaster-recovery.md).
## Dev — pull latest (or BACKUP_FILE=...) S3 backup → local mariadb. Validates DR chain.
fpp-restore-local: require-dev
	$(OP_RUN) ./apps/fpp/scripts/restore-mariadb-local.sh
## Dev — fresh sync from prod mariadb over SSH (no S3). Re-runnable.
# No OP_RUN: the VPS resolves the prod credentials remotely (inside the script's
# `ssh vps ... op run`), and the local half reads the dev container's own env.
# That keeps this runnable on the headless mini, where op has no biometric.
fpp-sync-from-prod: require-dev
	./apps/fpp/scripts/sync-mariadb-from-vps.sh
## Beta host — REPLACES the beta's data (next.free-planning-poker.com) with a fresh dump of v1's production
## MariaDB, through the importer in the fpp-api image (--replace, needs FPP_BETA=1 on the service). Stops
## fpp-api for the apply and starts it again on every exit (not when a rollout's container already runs). Pinned like fpp-api-up. docs/fpp-api.md.
## Cutover — the apex and www records: MODE=check [EXPECT=vercel|tunnel] reads; MODE=switch|back CONFIRM=yes
## changes production DNS in one batch (docs/fpp-api.md).
fpp-apex-dns: require-prod
	$(OP_RUN) env MODE=$(MODE) EXPECT=$(EXPECT) CONFIRM=$(CONFIRM) ./apps/fpp/scripts/apex-dns.sh
fpp-beta-refresh: require-prod
	@$(PIN_SH); PINS=$$(pin_all fpp-api:IMAGE_TAG) || exit 1; \
	[ -n "$$(echo $$PINS)" ] || { echo "no fpp-api container (make fpp-api-up first)"; exit 1; }; \
	$(OP_RUN) env $$PINS ./apps/fpp/scripts/beta-refresh.sh
## Interactive mariadb shell — works in both envs (resolves the local mariadb container).
fpp-shell:
	$(OP_RUN_ENV) sh -c 'MYSQL_PWD="$$MARIADB_ROOT_PASSWORD" docker exec -it -e MYSQL_PWD mariadb mariadb -u root "$$MARIADB_DB"'

## email-gateway stack (Bun + SES, RollHook-managed) — apps/email-gateway/compose.yml
## SQLite in /var/lib/email-gateway. RollHook deploys on push to jkrumm/email-gateway:master.
## The service is recreated pinned to the image its running container uses (IMAGE_TAG) — a bare
## `up -d` would pull the nonexistent :latest. No container yet = genesis start from :latest.
email-gateway-up: require-prod
	@$(ROLLHOOK_LOCK); rollhook_lock apps/email-gateway || exit 1; \
	$(PIN_SH); PINS=$$(pin_all email-gateway:IMAGE_TAG) || exit 1; \
	$(OP_RUN) env $$PINS docker compose -f apps/email-gateway/compose.yml up -d 8<&-
email-gateway-down: require-prod ; $(OP_RUN) docker compose -f apps/email-gateway/compose.yml down
## Materialize apps/email-gateway/.env from .env.tpl (via `op inject`). Required so
## RollHook's `docker compose up --scale` — which doesn't go through `op run` —
## can resolve ${VAR} interpolations in apps/email-gateway/compose.yml. Re-run
## after rotating email-gateway secrets. Resulting .env is 0640 owner:ROLLHOOK_GID and gitignored.
email-gateway-env: require-prod
	op --account tkrumm inject -i apps/email-gateway/.env.tpl -o apps/email-gateway/.env -f
	sudo chgrp $(ROLLHOOK_GID) apps/email-gateway/.env && chmod 640 apps/email-gateway/.env
	@echo "Wrote apps/email-gateway/.env (0640 owner:$(ROLLHOOK_GID), gitignored)"

## basalt-ui-draw stack (the hosted Draw API, RollHook-managed) — apps/basalt-ui-draw/compose.yml
## Pinned like email-gateway-up. With no container and no image of it on the host there is nothing to
## start: RollHook's first deploy (push to jkrumm/basalt-ui-draw) creates the container.
basalt-ui-draw-up: require-prod
	@$(ROLLHOOK_LOCK); rollhook_lock apps/basalt-ui-draw || exit 1; \
	$(PIN_SH); PINS=$$(pin_all basalt-ui-draw:IMAGE_TAG) || exit 1; \
	if [ -z "$$(echo $$PINS)" ] && [ -z "$$(docker image ls -q --filter 'reference=*/basalt-ui-draw:latest')" ]; then \
	  echo "  · basalt-ui-draw: no image yet, RollHook's first deploy starts it"; \
	else $(OP_RUN) env $$PINS docker compose -f apps/basalt-ui-draw/compose.yml --env-file apps/basalt-ui-draw/.env up -d 8<&-; fi
basalt-ui-draw-down: require-prod ; $(OP_RUN) docker compose -f apps/basalt-ui-draw/compose.yml --env-file apps/basalt-ui-draw/.env down
## Materialize apps/basalt-ui-draw/.env from .env.tpl (via `op inject`) plus the `proxy` network
## CIDR as BASALT_UI_DRAW_TRUSTED_PROXIES. 0640 owner:ROLLHOOK_GID, gitignored. Re-run after rotating
## any secret.
basalt-ui-draw-env: require-prod
	op --account tkrumm inject -i apps/basalt-ui-draw/.env.tpl -o apps/basalt-ui-draw/.env -f
	@CIDR=$$(docker network inspect proxy --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}'); \
	[ -n "$$CIDR" ] || { echo "  ✗ could not read the proxy network subnet"; exit 1; }; \
	echo "BASALT_UI_DRAW_TRUSTED_PROXIES=$$CIDR" >> apps/basalt-ui-draw/.env
	sudo chgrp $(ROLLHOOK_GID) apps/basalt-ui-draw/.env && chmod 640 apps/basalt-ui-draw/.env
	@echo "Wrote apps/basalt-ui-draw/.env (0640 owner:$(ROLLHOOK_GID), gitignored)"

## shutterflow stack (share server + signed imgproxy CDN, RollHook-managed) — apps/shutterflow/compose.yml
## shutterflow.app + cdn.shutterflow.app via the Cloudflare tunnel. RollHook deploys on push to
## jkrumm/shutterflow:master. shutterflow-up pins the running share image (never rolls back to a
## stale :latest); genesis start uses :latest. The running key broker image is
## pinned too; without a broker container `up` leaves its profile off, and shutterflow-key-broker-deploy
## creates it. The lock keeps that deploy from swapping it between pin and `up`.
SHUTTERFLOW_LOCK := /tmp/shutterflow-deploy.lock
shutterflow-up: require-prod
	@mkdir -p /home/jkrumm/shutterflow-releases && chmod 755 /home/jkrumm/shutterflow-releases
	@exec 9>$(SHUTTERFLOW_LOCK); flock 9 || exit 1; \
	$(ROLLHOOK_LOCK); rollhook_lock apps/shutterflow || exit 1; \
	$(PIN_SH); PINS=$$(pin_all shutterflow-share:SHUTTERFLOW_SHARE_IMAGE shutterflow-key-broker:SHUTTERFLOW_KEY_BROKER_IMAGE) || exit 1; \
	case "$$PINS" in *SHUTTERFLOW_KEY_BROKER_IMAGE=*) profile="--profile key-broker" ;; \
	  *) profile=""; echo "  · no key broker container — create it with make shutterflow-key-broker-deploy" ;; esac; \
	$(OP_RUN) env $$PINS docker compose -f apps/shutterflow/compose.yml --env-file apps/shutterflow/.env $$profile up -d 8<&-
shutterflow-down: require-prod ; $(OP_RUN) docker compose -f apps/shutterflow/compose.yml --env-file apps/shutterflow/.env --profile key-broker down

## Materialize apps/shutterflow/.env from .env.tpl (via `op inject`) plus the `proxy` network
## CIDR as SHUTTERFLOW_TRUSTED_PROXIES, and apps/shutterflow/key-broker.env (the key broker's own
## item only). That one holds an account-wide B2 key, so it is 0640 owner:ROLLHOOK_GID:
## RollHook's compose run (uid/gid 999) must read every env_file of the stack.
## Re-run after rotating any secret.
shutterflow-env: require-prod
	op --account tkrumm inject -i apps/shutterflow/.env.tpl -o apps/shutterflow/.env -f
	@CIDR=$$(docker network inspect proxy --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}'); \
	[ -n "$$CIDR" ] || { echo "  ✗ could not read the proxy network subnet"; exit 1; }; \
	echo "SHUTTERFLOW_TRUSTED_PROXIES=$$CIDR" >> apps/shutterflow/.env
	sudo chgrp $(ROLLHOOK_GID) apps/shutterflow/.env && chmod 640 apps/shutterflow/.env
	@echo "Wrote apps/shutterflow/.env (0640 owner:$(ROLLHOOK_GID), gitignored)"
	op --account tkrumm inject -i apps/shutterflow/key-broker.env.tpl -o apps/shutterflow/key-broker.tmp.env -f
	@chmod 640 apps/shutterflow/key-broker.tmp.env && sudo chgrp $(ROLLHOOK_GID) apps/shutterflow/key-broker.tmp.env && \
	  mv -f apps/shutterflow/key-broker.tmp.env apps/shutterflow/key-broker.env || { rm -f apps/shutterflow/key-broker.tmp.env; exit 1; }
	@echo "Wrote apps/shutterflow/key-broker.env (0640 owner:$(ROLLHOOK_GID), gitignored)"

## Build + push the key broker image (shutterflow 0040) from a shipped source tree — the same
## `git archive | ssh` step in key-broker-image.sh's header, TAG = the shipped commit's sha. Builds only;
## shutterflow-key-broker-deploy builds and deploys.
shutterflow-key-broker-image: require-prod
	@[ -n "$(TAG)" ] || { echo "  ✗ TAG=<shutterflow commit sha> required"; exit 1; }
	$(OP_RUN) ./apps/shutterflow/scripts/key-broker-image.sh $(TAG)

## Build, push and deploy the key broker stop-then-start (never two at once), back to the previous
## image if TAG does not become healthy: TAG=<40-char shutterflow sha> SRC_DIR=<shipped source tree>.
## Unattended; shutterflow's `make deploy` calls it over ssh.
shutterflow-key-broker-deploy: require-prod
	@[ -n "$$TAG" ] && [ -n "$$SRC_DIR" ] || { echo "  ✗ TAG=<40-char shutterflow sha> and SRC_DIR=<shipped source tree> required"; exit 1; }
	@exec 9>$(SHUTTERFLOW_LOCK); flock 9 || exit 1; \
	$(PIN_SH); PINS=$$(pin_all shutterflow-share:SHUTTERFLOW_SHARE_IMAGE) || exit 1; \
	$(OP_RUN) env $$PINS ./apps/shutterflow/scripts/key-broker-deploy.sh "$$TAG" "$$SRC_DIR"

## weatherorb.com — one static page (apps/weatherorb/site) served by nginx, no registry, no RollHook.
## V1's edge, account, egress and probe are gone (2026-11-17). `--remove-orphans` is what stops a
## leftover V1 service of the same compose project if one is still running.
weatherorb-up: require-prod
	$(OP_RUN) docker compose -f apps/weatherorb/compose.yml up -d --remove-orphans
weatherorb-down: require-prod ; $(OP_RUN) docker compose -f apps/weatherorb/compose.yml down

## Idempotent — self-hosted Actions runner for one private repo, REPO=jkrumm/<repo> [N=<instance>]
## (gh-runner user, rootless Docker, systemd, watchdog timer). Registration token on stdin; command
## + model in docs/gh-runner.md.
gh-runner-setup: require-prod
	sudo ./scripts/setup-gh-runner.sh setup "$(REPO)" "$(or $(N),1)"
## Unregister REPO's runner [N=<instance>], drop its service + directory (remove token on stdin).
gh-runner-remove: require-prod
	sudo ./scripts/setup-gh-runner.sh remove "$(REPO)" "$(or $(N),1)"
## Re-run setup for every installed runner after a change to the setup script (no token; restarts
## only runners whose config changed; a busy one is left running and the target fails).
gh-runner-reapply: require-prod
	sudo ./scripts/setup-gh-runner.sh reapply
## Run where gh is authenticated (mini/MacBook): give every private repo with workflows its VPS
## runner(s), then reapply on the VPS (DRY_RUN=1 to preview). Workflows still need runs-on: [self-hosted, vps].
gh-runner-sync:
	./scripts/gh-runner-sync.sh
## Idempotent — the user for test steps the mini sends here (rootless Docker, no prod access):
## docs/gh-runner.md → Test steps.
step-user-setup: require-prod
	sudo ./scripts/setup-step-user.sh
## Remove that user, its home, network rule and the user.slice CPU weight.
step-user-remove: require-prod
	sudo ./scripts/setup-step-user.sh --remove
## photo-gallery stack — static Astro gallery served by nginx from a host volume.
## Content lives at /home/jkrumm/photo-gallery-dist on the VPS; photo-flow CLI on the
## developer laptop rsyncs the built dist/ there. No registry, no RollHook — the
## container only serves files. First bring-up requires content already in place
## (at minimum index.html) so the healthcheck can pass.
photo-gallery-up:   require-prod ; $(OP_RUN) docker compose -f apps/photo-gallery/compose.yml up -d
photo-gallery-down: require-prod ; $(OP_RUN) docker compose -f apps/photo-gallery/compose.yml down

## imgproxy stack — image CDN at img.DOMAIN, sourcing a private B2 bucket.
## Stateless: no volumes, no DB. Cloudflare's edge cache is the CDN layer.
## Requires op://vps/imgproxy/* (read-only, bucket-scoped B2 key) to exist first.
imgproxy-up:   require-prod ; $(OP_RUN) docker compose -f apps/imgproxy/compose.yml up -d
imgproxy-down: require-prod ; $(OP_RUN) docker compose -f apps/imgproxy/compose.yml down

## --no-masking: the script never prints tokens or IDs, and masking would hide the hostname (it equals DOMAIN).
## Read-only Cloudflare edge-cache checklist for HOST (zone, DNS, tunnel ingress,
## Cache Rule, live probe) — docs/edge-cache.md. Exits 1 if any check fails.
edge-cache-status: require-prod
	@[ -n "$(HOST)" ] || { echo "usage: make edge-cache-status HOST=example.com"; exit 1; }
	$(SECRET_RUNNER) --no-masking --env-file=.env.tpl -- python3 scripts/edge-cache.py status $(HOST)

## Idempotently provision the edge-cache pattern for HOST (proxied CNAMEs, tunnel
## ingress, Cache Rule), preserving every other DNS/ingress/rule entry, then runs
## status. DRY_RUN=1 previews without writing.
edge-cache-apply: require-prod
	@[ -n "$(HOST)" ] || { echo "usage: make edge-cache-apply HOST=example.com [DRY_RUN=1]"; exit 1; }
	$(SECRET_RUNNER) --no-masking --env-file=.env.tpl -- python3 scripts/edge-cache.py apply $(HOST)

## basalt-ui-marketing stack (static Astro docs site, RollHook-managed) — apps/basalt-ui-marketing/compose.yml
## Stateless, no DB, no .env — the image bakes the built site; RollHook injects IMAGE_TAG.
## RollHook deploys on pushes to jkrumm/basalt-ui:master touching apps/marketing/**.
basalt-ui-marketing-up:   require-prod
	@$(ROLLHOOK_LOCK); rollhook_lock apps/basalt-ui-marketing || exit 1; \
	$(PIN_SH); PINS=$$(pin_all basalt-ui-marketing:IMAGE_TAG) || exit 1; \
	$(OP_RUN) env $$PINS docker compose -f apps/basalt-ui-marketing/compose.yml up -d 8<&-
basalt-ui-marketing-down: require-prod ; $(OP_RUN) docker compose -f apps/basalt-ui-marketing/compose.yml down
## The VPS's Postgres is declared in config/postgres/cluster.yaml and converged by the dotfiles
## tool over an ssh forward, so these run on the mini or the MacBook (not on the VPS) in either ENV.
## The mini's own Postgres is dotfiles' declaration (`make -C ~/SourceRoot/dotfiles pg-apply`).
DOTFILES ?= $(HOME)/SourceRoot/dotfiles
PG_CLUSTER = bun $(DOTFILES)/scripts/pg-cluster.ts
PG_CONFIG = $(CURDIR)/config/postgres/cluster.yaml

## What pg-apply would change on the VPS's Postgres (reads only, no secrets shown).
pg-plan:
	@$(PG_CLUSTER) plan --config $(PG_CONFIG) $(PG_ARGS)

## Converge the VPS's Postgres onto the declaration (idempotent, never drops; read pg-plan first).
pg-apply:
	@$(PG_CLUSTER) apply --config $(PG_CONFIG) $(PG_ARGS)

## Give each <schema>_ro role SELECT on the tables and sequences that already exist (idempotent).
## New ones come with the default privileges; run after pg-apply added a role or after a restore.
pg-ro-grants:
	@$(VPS_SH) "docker exec -i postgres sh -c 'exec psql -X -q -v ON_ERROR_STOP=1 -U \"\$$POSTGRES_USER\" -d \"\$$POSTGRES_DB\"'" < scripts/pg-ro-grants.sql

## Restart Postgres in place and wait for healthy (loads a pending setting; apps error meanwhile).
pg-restart: require-prod
	docker restart -t 60 postgres
	@for i in $$(seq 120); do \
	  if [ "$$(docker inspect -f '{{.State.Health.Status}}' postgres)" = healthy ] \
	    && docker exec postgres sh -c 'pg_isready -q -U "$$POSTGRES_USER" -d "$$POSTGRES_DB"'; then \
	    echo "✓ postgres: healthy"; exit 0; \
	  fi; \
	  sleep 1; \
	done; \
	echo "✗ postgres: not healthy after 120 s"; docker logs --tail=50 postgres; exit 1

## Prove the declaration: a scratch cluster here, built from it plus the newest nightly dump, is in sync.
pg-fresh-build:
	@DOTFILES=$(DOTFILES) ./scripts/pg-fresh-build.sh

## Internal: the container's address and nothing else; pg-plan runs it on the VPS to forward to it.
pg-address:
	@docker inspect -f '{{(index .NetworkSettings.Networks "postgres-net").IPAddress}}' postgres

## Materialize /etc/vps/*.env for cron jobs from cron/*.env.tpl (via op inject).
## Re-run after rotating a referenced secret.
cron-env-seed: require-prod
	./scripts/seed-cron-env.sh

## HyperDX agent user — idempotent, prod-only. Ensures op://vps/clickstack/AGENT_*
## resolves to a working HyperDX user + MCP-capable accessKey. Re-run after rotation.
hyperdx-agent-setup: require-prod
	./scripts/hyperdx-agent-setup.sh

## HyperDX local dev user — idempotent, dev-only. Registers/refreshes
## ~/.config/hyperdx/local.env (email/password/accessKey) against the local
## clickstack container. Safe to re-run.
hyperdx-dev-bootstrap: require-dev
	./scripts/hyperdx-dev-bootstrap.sh

## HyperDX ntfy webhook — idempotent, prod-only. Ensures webhook "ntfy alerts"
## posts to ntfy topic `alerts` with op://common/ntfy/TOKEN. Run before hyperdx-apply.
hyperdx-webhook-setup: require-prod
	./scripts/hyperdx-webhook-setup.sh

## Dashboards + alerts-as-code — export every dashboard and alert from ENV to
## observability/dashboards/*.json and observability/alerts/*.json.
hyperdx-export:
	./scripts/hyperdx-sync.sh export $(ENV)

## Dashboards + alerts-as-code — validate + upsert (by name) dashboards from
## observability/dashboards/ (or FILES=...), then alerts from
## observability/alerts/, into ENV.
hyperdx-apply:
	./scripts/hyperdx-sync.sh apply $(ENV) $(FILES)

## Delete the one alert, dashboard or webhook named NAME in ENV; its JSON goes to stdout.
## make -s hyperdx-delete ENV=prod KIND=alert NAME='<exact name>' > backup.json
hyperdx-delete:
	@./scripts/hyperdx-sync.sh delete $(ENV) "$(KIND)" "$(NAME)"

## Dev — one service only. `make up` / `make down` act on the whole dev project; these touch
## nothing else (no removal, the volume and the other services stay as they are).
## dev-redis-up does not skip on a held :6379 (unlike `make up`): asking for it by name means the dev valkey.
dev-mariadb-up: require-dev
	$(OP_RUN_DEV) docker compose -f compose.dev.yml up -d --wait mariadb

dev-mariadb-down: require-dev
	$(OP_RUN_DEV) docker compose -f compose.dev.yml stop mariadb

dev-redis-up: require-dev
	$(OP_RUN_DEV) docker compose -f compose.dev.yml up -d valkey

dev-redis-down: require-dev
	$(OP_RUN_DEV) docker compose -f compose.dev.yml stop valkey

## Dev — ClickStack is on demand (profile `observability`, `mem_limit: 2g`): `make up` skips it.
clickstack-up: require-dev
	$(OP_RUN_DEV) docker compose -f compose.dev.yml --profile observability up -d clickstack
	@$(MAKE) --no-print-directory clickstack-mounts-check

## Dev — assert the two config files reached the container as FILES. The mini's Colima VM mounts only the
## paths in dotfiles colima/mounts.mini.txt; a bind source outside them shows up as an EMPTY DIRECTORY, and
## the collector then runs without the :4319 receiver (curl exit 52 / ECONNRESET) while the UI answers 200.
clickstack-mounts-check: require-dev
	@docker exec clickstack test -f /etc/otelcol-contrib/custom.config.yaml -a -f /etc/clickhouse-server/users.d/dev-default.xml -a -f /etc/local/stop-order.sh \
	  || { echo "ERROR: clickstack config mounts are not files in the container (Colima VM does not mount $(CURDIR)/clickstack)."; \
	       echo "Fix: add '~/SourceRoot/vps/clickstack ro' to dotfiles colima/mounts.mini.txt, then 'make colima-restart' there."; exit 1; }

clickstack-down: require-dev
	$(OP_RUN_DEV) docker compose -f compose.dev.yml --profile observability stop clickstack

## Dev — save the dev ClickStack volumes, then replace them with a prod snapshot: SNAPSHOT=<dir> (docs/clickstack-upgrade.md).
clickstack-rehearse-restore: require-dev
	@test -n "$(SNAPSHOT)" || { echo "ERROR: SNAPSHOT=<snapshot dir> is required"; exit 1; }
	@# $(shell ./scripts/clickstack-snapshot.sh plan-restore "$(SNAPSHOT)")
	./scripts/clickstack-snapshot.sh restore-dev "$(SNAPSHOT)"

## Dev — restart clickstack only. Fixes a dead local ClickHouse process while
## the all-in-one container still reports healthy (the healthcheck only covers the UI).
clickstack-restart: require-dev
	$(OP_RUN_DEV) docker compose -f compose.dev.yml --profile observability restart clickstack

## Dev — pull the image of CLICKSTACK_TAG (default: prod's tag, compose.dev.yml) and recreate the
## container; data volumes persist.
clickstack-upgrade: require-dev
	$(OP_RUN_DEV) docker compose -f compose.dev.yml --profile observability pull clickstack
	$(OP_RUN_DEV) docker compose -f compose.dev.yml --profile observability up -d clickstack
	@$(MAKE) --no-print-directory clickstack-mounts-check

## Status — docker ps with name/status/ports
ps:
	docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"

## Manual Postgres → S3 backup (cron 03:00 in prod; manual via this target).
backup: require-prod
	$(OP_RUN) ./scripts/backup-pg.sh
# NOTE: restoring PROD Postgres from S3 has NO make target by design — it overwrites
# production. It is a gated, human-only DR tool: scripts/restore-pg.sh
# (see docs/disaster-recovery.md).
## Dev — pull latest (or BACKUP_FILE=...) S3 pg backup → the Homebrew Postgres (socket /tmp:5432, OS user)
## of the machine it runs on, which must already have ${POSTGRES_DB}. Validates DR chain.
## Drops and restores the dump's schemas in ${POSTGRES_DB}; the database itself stays.
## MacBook-only: keeps the full .env.tpl because it needs the S3 backup credential,
## which is deliberately not cached on the mini. To get prod DATA onto the mini use
## pg-sync-schema (pg_dump over SSH, no credential) — this target is the DR drill.
## Every other database (agent_workflows, shared, …) is not touched.
restore-local: require-dev
	$(OP_RUN) ./scripts/restore-pg-local.sh
## Dev — converge the local MariaDB root password onto .env.dev.tpl. Idempotent.
## The MariaDB image applies its password variable ONLY when initializing an EMPTY data
## directory, so a volume created before the dev-only credentials existed keeps
## whatever password initialized it — silently, with a healthy container and a passing
## healthcheck, because that uses the unix socket. Only TCP connections fail.
dev-db-passwords: require-dev
	$(OP_RUN_DEV) ./scripts/dev-db-passwords.sh

## Dev — back up the maintained Postgres on the mini to the HomeLab now (what the 03:15
## LaunchAgent runs). Globals + every database + a row-count manifest, checksum-verified
## after upload, newest 14 kept. No secret needed: dumps over the unix socket of the
## Homebrew server.
dev-pg-backup: require-dev
	./scripts/backup-pg-dev.sh

## Dev — restore drill: newest HomeLab backup (or BACKUP=<name>) → scratch databases →
## exact row counts vs the source recorded at backup time → scratch dropped. Exits non-zero
## on any mismatch. Never touches a database it did not create.
dev-pg-restore-drill: require-dev
	./scripts/restore-drill-pg-dev.sh

## Dev — readiness probe of the mini Postgres (one line, exit 0/1). Fed to the devhost heartbeat.
dev-pg-health: require-dev
	./scripts/health-pg-dev.sh

## Dev (mini) — install the two backup LaunchAgents (nightly backup, the factory's daytime dump)
## from THIS checkout (main checkout, not a worktree: the plists hard-code the path). Idempotent.
PG_DEV_AGENTS := vps-pg-backup vps-factory-dump
dev-pg-launchd: require-dev
	@[ "$$(git rev-parse --path-format=absolute --git-dir)" = "$$(git rev-parse --path-format=absolute --git-common-dir)" ] \
		|| { echo "refusing: run from the main vps checkout, not a linked worktree ($(CURDIR))"; exit 1; }
	@mkdir -p "$(HOME)/Library/LaunchAgents" "$(HOME)/Library/Logs"
	@set -e; for job in $(PG_DEV_AGENTS); do \
		plist="$(HOME)/Library/LaunchAgents/com.jkrumm.$$job.plist"; \
		sed -e 's#__HOME__#$(HOME)#g' -e 's#__VPS_DIR__#$(CURDIR)#g' launchd/com.jkrumm.$$job.plist.template > "$$plist"; \
		plutil -lint "$$plist" >/dev/null; \
		launchctl bootout gui/$$(id -u)/com.jkrumm.$$job 2>/dev/null || true; \
		launchctl bootstrap gui/$$(id -u) "$$plist"; \
		echo "  ✓ com.jkrumm.$$job loaded — log ~/Library/Logs/$$job.log"; \
	done

dev-pg-launchd-remove: require-dev
	@for job in $(PG_DEV_AGENTS); do \
		launchctl bootout gui/$$(id -u)/com.jkrumm.$$job 2>/dev/null || true; \
		rm -f "$(HOME)/Library/LaunchAgents/com.jkrumm.$$job.plist" "$(HOME)/.local/state/jobs/com.jkrumm.$$job.json"; \
		echo "  ✓ com.jkrumm.$$job removed (plist and jobrun record)"; \
	done

## Dev (mini) — install the GitHub Actions telemetry LaunchAgent (one poll tick a minute → ClickStack)
## from THIS checkout (main checkout, not a worktree: the plist hard-codes the path). Idempotent.
## docs/observability.md → CI telemetry.
gh-actions-launchd: require-dev
	@[ "$$(git rev-parse --path-format=absolute --git-dir)" = "$$(git rev-parse --path-format=absolute --git-common-dir)" ] \
		|| { echo "refusing: run from the main vps checkout, not a linked worktree ($(CURDIR))"; exit 1; }
	@mkdir -p "$(HOME)/Library/LaunchAgents" "$(HOME)/Library/Logs"
	@sed -e 's#__HOME__#$(HOME)#g' -e 's#__VPS_DIR__#$(CURDIR)#g' launchd/com.jkrumm.vps-gh-actions-telemetry.plist.template \
		> "$(HOME)/Library/LaunchAgents/com.jkrumm.vps-gh-actions-telemetry.plist"
	@plutil -lint "$(HOME)/Library/LaunchAgents/com.jkrumm.vps-gh-actions-telemetry.plist" >/dev/null
	@launchctl bootout gui/$$(id -u)/com.jkrumm.vps-gh-actions-telemetry 2>/dev/null || true
	@launchctl bootstrap gui/$$(id -u) "$(HOME)/Library/LaunchAgents/com.jkrumm.vps-gh-actions-telemetry.plist"
	@echo "  ✓ com.jkrumm.vps-gh-actions-telemetry loaded — every 60 s, log ~/Library/Logs/vps-gh-actions-telemetry.log"

gh-actions-launchd-remove: require-dev
	@launchctl bootout gui/$$(id -u)/com.jkrumm.vps-gh-actions-telemetry 2>/dev/null || true
	@rm -f "$(HOME)/Library/LaunchAgents/com.jkrumm.vps-gh-actions-telemetry.plist" "$(HOME)/.local/state/jobs/com.jkrumm.vps-gh-actions-telemetry.json"
	@echo "  ✓ com.jkrumm.vps-gh-actions-telemetry removed (plist and jobrun record; the poller state stays in ~/.local/state/gh-actions-telemetry)"

## Dev (mini) — one poll tick by hand with the LaunchAgent's secrets; prints the tick's counters.
gh-actions-telemetry-run: require-dev
	@secrets-run run --env-file=launchd/gh-actions-telemetry.env.tpl -- python3 -I scripts/gh-actions-telemetry.py

## Dev — DESTROY and re-initialize the local FPP MariaDB volume. Destructive.
## The only in-place way to change a root password whose volume predates the
## dev-only credentials: unlike Postgres, MariaDB root has no socket-trust path,
## so an ALTER needs the CURRENT password — prod's, deliberately not cached here.
## Re-init is the route that needs no prod credential at all. Repopulate after
## with `make fpp-sync-from-prod`, which also needs none.
## Guarded: pass CONFIRM=yes.
dev-mariadb-reset: require-dev
	@[ "$(CONFIRM)" = "yes" ] || { \
		echo "refusing: this DELETES volume $(MARIADB_DEV_VOLUME) and every local FPP row in it."; \
		echo "re-run with CONFIRM=yes (then: make fpp-sync-from-prod)"; exit 1; }
	$(OP_RUN_DEV) docker compose -f compose.dev.yml rm -sf mariadb
	docker volume rm $(MARIADB_DEV_VOLUME)
	$(OP_RUN_DEV) docker compose -f compose.dev.yml up -d mariadb
	@echo "  ✓ mariadb re-initialized from .env.dev.tpl — now run 'make fpp-sync-from-prod'"

## Dev — per-schema sync from prod (SCHEMA=argo). Least-priv, leaves other schemas intact.
## The only way prod data reaches the mini: the local Postgres is a maintained instance
## (agent_workflows lives in it), so there is deliberately no whole-DB sync.
pg-sync-schema: require-dev
	SCHEMA="$(SCHEMA)" $(OP_RUN_DEV) ./scripts/sync-pg-schema-from-vps.sh

## UFW status + rules — prod-only (the dev box has its own firewall).
firewall: require-prod
	sudo ./scripts/firewall.sh

## Interactive psql shell. Dev: the mini's Postgres (socket /tmp:5432, OS user, database `postgres`;
## DB=<name> for another). Prod: the infra container.
shell-postgres:
	@if [ "$(ENV)" = "prod" ]; then \
		$(OP_RUN) sh -c 'docker exec -it postgres psql -U "$$POSTGRES_USER" -d "$$POSTGRES_DB"'; \
	else \
		/opt/homebrew/opt/postgresql@18/bin/psql -h /tmp -p 5432 -d "$(or $(DB),postgres)"; \
	fi

## Non-interactive psql: SQL on stdin, results on stdout (no TTY — usable over
## plain ssh and from agents). Same targets as shell-postgres.
##   make sql-postgres <<< "SELECT schemaname, count(*) FROM pg_tables GROUP BY 1"
sql-postgres:
	@if [ "$(ENV)" = "prod" ]; then \
		$(OP_RUN) sh -c 'docker exec -i postgres psql -U "$$POSTGRES_USER" -d "$$POSTGRES_DB" -v ON_ERROR_STOP=1'; \
	else \
		/opt/homebrew/opt/postgresql@18/bin/psql -h /tmp -p 5432 -d "$(or $(DB),postgres)" -v ON_ERROR_STOP=1; \
	fi

## Exact per-table row counts (Postgres all schemas + MariaDB fpp). Read-only,
## both envs, diff-friendly — use to verify two DB states match after sync/restore.
db-counts:
	ENV=$(ENV) ./scripts/db-counts.sh

## Reclaim disk: stopped containers, unused images, build cache. Both envs. Never touches volumes.
prune:
	@echo "→ Pruning stopped containers..."
	@# A frozen v1 keeps its stopped fpp-server for the thaw.
	@docker container prune -f $(if $(wildcard $(V1_FROZEN_MARKER)),--filter "label!=com.docker.compose.service=fpp-server")
	@echo ""
	@echo "→ Pruning unused images (tagged + dangling; RollHook's kept)..."
	@-bash scripts/prune-images.sh --older-than 0
	@echo ""
	@echo "→ Pruning build cache..."
	@docker builder prune -af
	@echo ""
	@echo "✓ Done. Volumes left intact — run 'docker volume prune' manually if you really mean it."

# Repo contract — the four targets every repo with a runtime ships.
# Spec: dotfiles docs/agents-md.md §Repo contract. check is local and
# side-effect-free; deploy / verify / logs act on one app at a time via APP=<name>,
# and deploy / verify also run with no APP (diff-derived / last-deployed).
# Faces: AGENTS.md → Validate / Deploy / Verify & Monitor / Gotchas.

# Known apps — the app directories under apps/. Both error paths list these.
KNOWN_APPS := basalt-ui-draw basalt-ui-marketing email-gateway fpp imgproxy photo-gallery shutterflow weatherorb

# Files changed since the last recorded deploy → the targets `make deploy` (no
# APP) applies. `apps/<name>/**` maps to that app; the shared stacks map to their
# own target so a change restarts one stack, not every app. Bind-mounted content that `up -d`
# would not pick up maps to a scoped force-recreate (traefik-conf, clickstack-conf), host files
# to an install step (cron, fail2ban), and dashboards/alerts to a hint (hyperdx: needs
# `make hyperdx-apply`, which this target never runs). traefik/dynamic/ is published by
# traefik-sync at the start of every deploy (traefik-dynamic). cron/*.env.tpl is seeded by
# `make cron-env-seed` and does not map.
# Recursive (=) on purpose: `git diff` runs only when deploy actually needs it.
DEPLOY_AFFECTED = $(shell old=$$(cat .deploy-sha 2>/dev/null) || exit 0; [ -n "$$old" ] || exit 0; \
	git diff --name-only "$$old" HEAD -- | \
	awk -f scripts/deploy-affected.awk | \
	awk '!seen[$$0]++')

# app → primary compose service(s). RollHook-managed apps have no
# container_name (the name is dynamic), so verify/logs resolve the running
# container by this service label instead of a hard-coded name.
APP_SERVICE_basalt-ui-draw      := basalt-ui-draw
APP_SERVICE_basalt-ui-marketing := basalt-ui-marketing
APP_SERVICE_email-gateway       := email-gateway
APP_SERVICE_fpp                 := fpp-server fpp-api fpp-analytics
# Present while v1's writes are frozen (apps/fpp/scripts/v1-freeze.sh writes it).
V1_FROZEN_MARKER := apps/fpp/.v1-frozen
APP_SERVICE_imgproxy            := imgproxy
APP_SERVICE_photo-gallery       := photo-gallery
APP_SERVICE_shutterflow         := shutterflow-share
APP_SERVICE_weatherorb          := weatherorb-site
# Apps whose first image does not exist yet: verify passes them while the host has neither a
# container nor an image of the service. Drop an app once RollHook has deployed it.
FIRST_DEPLOY_PENDING := basalt-ui-draw

# PyYAML for the compose lint: the system python3 when it has it (CI installs it), else uv's.
# No docker call anywhere in `check` — a check runs on the native toolchain (dotfiles rules/run-on-mini.md).
PY_YAML := $(if $(shell python3 -I -c 'import yaml' 2>/dev/null && echo y),python3,uv run --no-project --with pyyaml python3)

## Local validation: compose YAML + invariants + shell syntax — no server, no Docker, no secrets.
# The parts run side by side (scripts/run-parallel.sh), so none may write into the tree or to a fixed path.
CHECK_PARTS = _check-shell _check-compose _check-standard _check-hyperdx _check-gh-actions _check-registry _check-deploy _check-disk _check-backup _check-leads
check:
	@MAKE="$(MAKE)" bash scripts/run-parallel.sh $(CHECK_PARTS)
	@echo "OK: local validation passed"

_check-shell:
	@echo "→ bash -n over shell scripts"; \
	for f in scripts/*.sh apps/*/scripts/*.sh clickstack/*.sh agent/*.sh; do bash -n "$$f" || exit 1; done
	@if command -v shellcheck >/dev/null 2>&1; then \
		echo "→ shellcheck -S warning"; \
		shellcheck -S warning scripts/*.sh apps/*/scripts/*.sh clickstack/*.sh agent/*.sh || exit 1; \
	else echo "WARN: shellcheck not installed — skipping (CI runs it)"; fi

_check-compose:
	@echo "→ compose invariant lint + tests"
	@$(PY_YAML) scripts/lint-compose.py
	@$(PY_YAML) -I -m unittest discover -s scripts -p 'test_lint_compose.py'

_check-standard:
	@$(PY_YAML) -I -m unittest discover -s scripts -p 'test_telemetry_lint.py'
	@$(PY_YAML) -I -m unittest discover -s scripts -p 'test_gen_standard_observability.py'
	@$(MAKE) --no-print-directory gen-standard-check

_check-hyperdx:
	@python3 -I -m unittest discover -s scripts -p 'test_hyperdx_sync.py'

_check-gh-actions:
	@python3 -I -W ignore -m unittest discover -s scripts -p 'test_gh_actions_telemetry.py'

_check-registry:
	@[ ! -f $(HOME)/SourceRoot/dotfiles/scripts/mini-registry.ts ] || ! command -v bun >/dev/null 2>&1 || bun $(HOME)/SourceRoot/dotfiles/scripts/mini-registry.ts lint

_check-backup:
	@bash scripts/test_backup_restore.sh
	@bash scripts/test_backup_key_broker_state.sh

_check-deploy:
	@bash scripts/test_deploy_affected.sh
	@bash scripts/test_deploy_verify.sh
	@bash scripts/test_traefik_sync.sh
	@bash scripts/test_exp_sweep.sh
	@bash scripts/test_key_broker_deploy.sh
	@bash scripts/test_rollhook_lock.sh

_check-leads:
	@bash scripts/test_factory_leads.sh

_check-disk:
	@bash scripts/test_prune_images.sh
	@bash scripts/test_disk_pressure.sh
	@bash scripts/test_gh_runner_clean.sh
	@bash scripts/test_gh_runner_watchdog.sh
	@bash scripts/test_clickstack_snapshot.sh
	@bash scripts/test_clickstack_stop.sh
	@bash scripts/test_backup_factory_files.sh
	@bash scripts/test_backup_factory_schema.sh
	@python3 -I -W ignore -m unittest discover -s scripts -p 'test_disk_budget.py'

## Write the dashboard and three alerts of every registry entry marked `standard:` into observability/
## (docs/observability.md → Standard defaults). gen-standard-check fails when a committed file differs.
gen-standard:
	@$(PY_YAML) scripts/gen-standard-observability.py $(GEN_ARGS)
gen-standard-check:
	@$(PY_YAML) scripts/gen-standard-observability.py --check $(GEN_ARGS)

## Telemetry lint (factory hygiene probe): observability/services.yaml against what prod ClickHouse
## received — keyless over `ssh vps`, read-only. Exit 0 clean, 1 findings, 2 prod unreadable.
## Rules and how to silence one: docs/observability.md → Telemetry lint.
telemetry-lint:
	@$(PY_YAML) scripts/telemetry-lint.py

## The factory's findings probe: the telemetry lint with exit 0 on findings, non-zero if prod is unreadable.
# The factory (project.yaml → hygiene.probes) reads finding lines only from a probe that succeeded.
findings:
	@$(PY_YAML) scripts/telemetry-lint.py --probe

# deploy is the config-apply half of shipping: run it ON THE VPS (ENV=prod)
# after `git pull`. It dispatches to the app's existing <app>-up target, which
# recreates the app from apps/<app>/compose.yml while pinning the currently
# running image — so a config change never rolls a RollHook app back to a stale
# :latest (see AGENTS.md → RollHook). New app *code* is deployed by RollHook on
# push (CI), never here.
#
# Per-app mapping — decided from the Makefile + the RollHook section:
#   basalt-ui-draw → basalt-ui-draw-up ·
#   basalt-ui-marketing → basalt-ui-marketing-up · email-gateway → email-gateway-up ·
#   fpp → fpp-up · imgproxy → imgproxy-up ·
#   photo-gallery → photo-gallery-up ·
#   shutterflow → shutterflow-up · weatherorb → weatherorb-up
#
# With no APP (the repo-contract loop) deploy applies that same per-app dispatch
# to whatever `git diff --name-only $(cat .deploy-sha) HEAD` reports (see
# DEPLOY_AFFECTED above), then records HEAD + the deployed list in .deploy-sha /
# .deploy-apps (both gitignored). A missing .deploy-sha seeds the baseline and
# deploys nothing; a diff touching no app or stack prints "nothing to deploy"
# and exits 0.
## Apply a merged vps-repo change on the VPS: make deploy [APP=<name>].
deploy:
ifeq ($(ON_VPS),)
	@# Off the VPS (the mini runs plain `make deploy`): pull there and run it there —
	@# every <app>-up is require-prod, and .deploy-sha/.deploy-apps live on the VPS checkout.
	@ssh vps "cd ~/vps && git pull --ff-only -q && ENV=prod make --no-print-directory deploy$(if $(APP), APP=$(APP))"
else
ifeq ($(APP),)
	@# A baseline git cannot diff against reads as "nothing changed": fail before it can move.
	@[ ! -f .deploy-sha ] || git diff --name-only "$$(cat .deploy-sha)" HEAD -- >/dev/null \
	  || { echo "ERROR: cannot diff the recorded deploy commit '$$(cat .deploy-sha)' against HEAD — nothing deployed, baseline kept. Deploy with APP=<name>, or remove .deploy-sha to re-seed it from HEAD."; exit 1; }
endif
	@# First: an app recreated below may name a middleware the same pull added.
	@$(MAKE) --no-print-directory traefik-sync
ifeq ($(APP),)
	@if [ ! -f .deploy-sha ]; then echo "  no .deploy-sha — recording HEAD as the deploy baseline, deploying nothing"; \
	elif [ -z "$(DEPLOY_AFFECTED)" ]; then echo "nothing to deploy (no app or stack file changed)"; \
	else echo "→ affected: $(DEPLOY_AFFECTED)"; fi
	@$(MAKE) --no-print-directory _deploy-affected APPS="$(DEPLOY_AFFECTED)"
	@git rev-parse HEAD > .deploy-sha; printf '%s\n' "$(DEPLOY_AFFECTED)" > .deploy-apps
else
	@[ "$(filter $(APP),$(KNOWN_APPS))" = "$(APP)" ] || { echo "ERROR: unknown app '$(APP)'"; echo "known apps: $(KNOWN_APPS)"; exit 1; }
	@$(MAKE) --no-print-directory $(APP)-up
endif
endif

## Publish traefik/dynamic to the directory Traefik watches (traefik/live); it reloads without a restart.
traefik-sync: require-prod
	@./scripts/traefik-sync.sh

## Recreate only traefik / clickstack: their config is bind-mounted, so a plain `up -d` keeps the
## old container (and old config) running. Scoped (--no-deps) — nothing else in the stack churns.
traefik-recreate: require-prod traefik-sync
	$(OP_RUN) docker compose -f compose.networking.yml up -d --force-recreate --no-deps traefik
clickstack-recreate: require-prod
	$(OP_RUN) docker compose -f compose.monitoring.yml up -d --force-recreate --no-deps --wait --wait-timeout 300 clickstack
## Prod — stop ClickStack, tar its Mongo and ClickHouse volumes to ~/clickstack-snapshots/, start it; keeps one (docs/clickstack-upgrade.md).
clickstack-snapshot: require-prod
	@# $(shell ./scripts/clickstack-snapshot.sh plan)
	$(OP_RUN) ./scripts/clickstack-snapshot.sh snapshot
## Recreate host-agent and host-probe after a change to agent/config/*.yaml: the file is bind-mounted, so `up -d` alone keeps the old one running.
host-agent-recreate: require-prod
	$(OP_RUN) docker compose -f compose.monitoring.yml up -d --build --force-recreate --no-deps host-agent host-probe

## Reinstall cron/* (not the *.env.tpl seeds) into /etc/cron.d, same install as setup.sh. Idempotent.
cron-install: require-prod
	@for f in cron/*; do \
	  case "$$f" in *.env.tpl) continue ;; esac; \
	  sudo install -o root -g root -m 644 "$$f" "/etc/cron.d/$${f#cron/}" || exit 1; \
	  echo "  ✓ /etc/cron.d/$${f#cron/}"; \
	done

## The room for factory lead containers: walled network, capped slice, folders, herdr-core, boot unit. Idempotent.
factory-leads: require-prod
	sudo ./scripts/factory-leads.sh setup

## Apply the journal size cap (config/journald-vps.conf) and trim the journal to it. Idempotent.
journald-install: require-prod
	sudo install -D -o root -g root -m 644 config/journald-vps.conf /etc/systemd/journald.conf.d/vps.conf
	sudo systemctl restart systemd-journald
	sudo journalctl --vacuum-size=1G
	@journalctl --disk-usage

## Reinstall the MariaDB fail2ban filter + jail (paths from setup.sh) and reload fail2ban.
fail2ban-install: require-prod
	sudo install -o root -g root -m 644 apps/fpp/fail2ban/filter-mariadb-auth.conf /etc/fail2ban/filter.d/mariadb-auth.conf
	sudo install -o root -g root -m 644 apps/fpp/fail2ban/jail-mariadb.conf /etc/fail2ban/jail.d/mariadb.conf
	sudo systemctl reload fail2ban

# Internal: run one `deploy` per affected token. Infra stacks are not in
# KNOWN_APPS, so they call their <stack>-up directly; apps go back through
# `deploy APP=` to reuse its validation and dispatch.
_deploy-affected:
	@for a in $(APPS); do \
	  case "$$a" in \
	    networking|infra|monitoring) $(MAKE) --no-print-directory $$a-up || exit 1 ;; \
	    traefik-dynamic) echo "  · traefik/dynamic published above (hot reload)" ;; \
	    traefik-conf) $(MAKE) --no-print-directory traefik-recreate || exit 1 ;; \
	    clickstack-conf) $(MAKE) --no-print-directory clickstack-recreate || exit 1 ;; \
	    host-agent-conf) $(MAKE) --no-print-directory host-agent-recreate || exit 1 ;; \
	    cron) $(MAKE) --no-print-directory cron-install || exit 1 ;; \
	    fail2ban) $(MAKE) --no-print-directory fail2ban-install || exit 1 ;; \
	    factory-leads) $(MAKE) --no-print-directory factory-leads || exit 1 ;; \
	    hyperdx) echo "  · observability/ changed — run 'make hyperdx-apply ENV=prod' (dashboards/alerts are not applied by deploy)" ;; \
	    *) case " $(KNOWN_APPS) " in *" $$a "*) ;; *) echo "  · skip $$a (no longer in this repo)"; continue ;; esac; \
	       $(MAKE) --no-print-directory deploy APP=$$a || exit 1 ;; \
	  esac; \
	done

## Probe production health: make verify [APP=<name>]. With no APP, verifies every
## app recorded in .deploy-apps by the last `make deploy`, or every known app when
## it recorded none (infra stacks have no app health check). Exits non-zero if any app is unhealthy.
verify:
ifeq ($(ON_VPS),)
	@# Off the VPS (the mini runs plain `make verify`): pull there and run it there —
	@# every <app>-up is require-prod, and .deploy-sha/.deploy-apps live on the VPS checkout.
	@ssh vps "cd ~/vps && git pull --ff-only -q && ENV=prod make --no-print-directory verify$(if $(APP), APP=$(APP))"
else
ifeq ($(APP),)
	@apps=""; \
	for a in $$(cat .deploy-apps 2>/dev/null); do \
	  case " $(KNOWN_APPS) " in *" $$a "*) apps="$$apps $$a" ;; *) echo "  · skip $$a (no app health check)" ;; esac; \
	done; \
	if [ -z "$$apps" ]; then apps="$(KNOWN_APPS)"; echo "→ the last deploy recorded no app — verifying every known app: $$apps"; \
	else echo "→ verifying last deployed:$$apps"; fi; \
	failed=0; \
	for a in $$apps; do \
	  $(MAKE) --no-print-directory verify APP=$$a || failed=1; \
	done; \
	exit $$failed
else
	@[ "$(filter $(APP),$(KNOWN_APPS))" = "$(APP)" ] || { echo "ERROR: unknown app '$(APP)'"; echo "known apps: $(KNOWN_APPS)"; exit 1; }
	@case "$(APP)" in \
		weatherorb)          url="https://weatherorb.com/" ;; \
		shutterflow)         url="https://shutterflow.app/health" ;; \
		basalt-ui-marketing) url="https://basalt-ui.com/" ;; \
		*)                   url="" ;; \
	esac; \
	if [ -n "$$url" ]; then \
		echo "→ curl -fsS $$url"; \
		curl -fsS --max-time 20 "$$url" >/dev/null || { echo "✗ $(APP): unhealthy ($$url)"; exit 1; }; \
		echo "✓ $(APP): healthy"; \
	else \
		for s in $(filter-out $(if $(wildcard $(V1_FROZEN_MARKER)),fpp-server),$(APP_SERVICE_$(APP))); do \
			id=$$(docker ps -q --filter label=com.docker.compose.service=$$s | head -1); \
			if [ -z "$$id" ] && [ -n "$(filter $(APP),$(FIRST_DEPLOY_PENDING))" ] && [ -z "$$(docker image ls -q --filter "reference=*/$$s")" ]; then \
			  echo "  · $$s: no image yet (awaiting RollHook's first deploy, skipped)"; continue; \
			fi; \
			[ -n "$$id" ] || { echo "✗ $(APP): no running container for service $$s"; exit 1; }; \
			st=$$(docker inspect -f '{{.State.Health.Status}}' $$id); \
			[ "$$st" = "healthy" ] || { echo "✗ $(APP): $$s is $$st"; exit 1; }; \
			echo "✓ $$s: healthy"; \
		done; \
	fi
endif
endif

## Print the deployed commit sha (one line, read-only): the VPS checkout's HEAD, which `make deploy` pulls and applies.
version:
ifeq ($(ON_VPS),)
	@ssh vps "cd ~/vps && git rev-parse HEAD"
else
	@git rev-parse HEAD
endif

## Bounded 200-line tail of one app's production container, then exits (no -f): make logs APP=<name>.
## On the VPS (ON_VPS, see the top) docker runs locally — the VPS cannot `ssh vps` to itself.
VPS_SH := $(if $(ON_VPS),sh -c,ssh vps)
logs:
	@[ -n "$(APP)" ] || { echo "usage: make logs APP=<app>"; echo "known apps: $(KNOWN_APPS)"; exit 1; }
	@[ "$(filter $(APP),$(KNOWN_APPS))" = "$(APP)" ] || { echo "ERROR: unknown app '$(APP)'"; echo "known apps: $(KNOWN_APPS)"; exit 1; }
	@first=$(firstword $(APP_SERVICE_$(APP))); \
	id=$$($(VPS_SH) "docker ps -q --filter label=com.docker.compose.service=$$first" | head -1); \
	[ -n "$$id" ] || { echo "no running container for service $$first"; exit 1; }; \
	$(VPS_SH) "docker logs --tail=200 $$id"
