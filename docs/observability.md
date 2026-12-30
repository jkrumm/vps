# Observability — ClickStack + OTLP

End-to-end OpenTelemetry tracing across Traefik, every VPS service, and
browser-side SPAs. The whole pipeline runs on this VPS — single instance of
`clickhouse/clickstack-all-in-one` (ClickHouse + OTel Collector + HyperDX UI +
MongoDB) at `clickstack`, exposed publicly only via Traefik on `hyperdx.${DOMAIN}`
(Tailscale-only) and `otel.${DOMAIN}` (browser OTLP ingest).

## Architecture

```
                                         ┌─────────────────────────────────┐
                                         │  clickstack container           │
                                         │                                 │
   Browser SDK (any app frontend)        │   ┌─────────────────────────┐   │
   ───────────────────────────────►      │   │ otlp/hyperdx receiver   │   │
   <app>.${DOMAIN}/v1/traces             │   │   :4317 grpc  AUTHED    │   │
   <app>.${DOMAIN}/v1/logs               │   │   :4318 http  AUTHED    │   │
   (or otel.${DOMAIN}/v1/...)            │   └────────────┬────────────┘   │
                                         │                ▼                │
                                         │       traces/logs/metrics       │
                                         │           pipelines             │
                                         │                ▲                │
   Traefik (own request spans)           │                │                │
   VPS-internal services                 │   ┌────────────┴────────────┐   │
   (docker monitoring-net only)          │   │ otlp/internal receiver  │   │
   ────────────────────────────────►     │   │   :4319 http  NO AUTH   │   │
   clickstack:4319                       │   │   (docker bridge only)  │   │
                                         │   └─────────────────────────┘   │
                                         └─────────────────────────────────┘
```

**Two-tier ingest, two trust boundaries:**

| Tier | Port | Auth | Trust boundary | Used by |
|-|-|-|-|-|
| Public | `:4318` (http) / `:4317` (grpc) | `bearertokenauth` | Public ingress via Traefik + ingestion key | Browser SDKs (any frontend), the Mac mini's services (argo-api, iris-server, agent-workflows, opencode) via `otel.<domain>` |
| Internal | `:4319` (http) | none | docker `monitoring-net` membership, or a host process on loopback (not CI jobs) | Traefik, imgproxy, fpp-server, fpp-analytics, email-gateway, shutterflow-*, rollhook, host-agent |

The `:4319` port has no Traefik label. Containers reach it on `monitoring-net`; its one
host binding is `127.0.0.1:4319`, for `host-agent` in the host network namespace
("Why two containers"). The trust boundary is the docker network plus the host's loopback,
where `gh-runner-net.service` refuses the port to CI jobs (`docs/gh-runner.md` → Security model).

## Why the two tiers exist — the bugs that forced it

Two stuck upstream issues prevent Traefik from sending an OTLP auth header
reliably:

1. **Traefik static YAML does not substitute `${VAR}` in header values.** Empirically
   verified: with `tracing.otlp.http.headers.authorization: "${HYPERDX_API_KEY}"`,
   Traefik's debug config dump shows the loaded header value as the literal string
   `${HYPERDX_API_KEY}`, not the substituted token. (Traefik's YAML loader has
   never supported shell-style interpolation; only the dynamic *file provider* supports
   Go-template `{{ env "X" }}`.)

2. **The env-var route for header maps is broken in Traefik 3.3–3.6.** Setting
   `TRAEFIK_TRACING_OTLP_HTTP_HEADERS_authorization=<token>` does not populate the
   headers map at all — the `headers` key is absent from the loaded static config.
   See [traefik-helm-chart#1361](https://github.com/traefik/traefik-helm-chart/issues/1361)
   — acknowledged as a bug, closed for inactivity, unfixed in 3.6.

Meanwhile, ClickStack's `:4318` receiver enforces `bearertokenauth/hyperdx` and
the base config is locked by OpAMP — no env var to disable it, no override
(only merge — see below). Inlining the token in `traefik.yml` was rejected
because the VPS repo is public on GitHub and the token wouldn't be rotatable
without a code edit.

**Resolution**: add a *second* unauthed receiver instance on `:4319` bound only to
the docker bridge. The trust boundary moves from "the bearer token" to "membership
in `monitoring-net`", which is acceptable for a single-host VPS where every container
is ours.

## Telemetry contract

Every service that sends telemetry to this ClickStack follows these rules. ClickHouse is the
single source of truth, so a name or value that differs between services cannot be queried
across them. The registry of who emits what is [`observability/services.yaml`](../observability/services.yaml);
a service that is not in it does not exist as far as dashboards and alerts are concerned.

| Attribute | Rule |
|-|-|
| `service.name` | `<product>-<role>` (`fpp-server`, `shutterflow-share`); a single-process product may use the bare product name. Must be listed in the registry. |
| `service.namespace` | The product, required (`free-planning-poker`, `shutterflow`; platform services of this repo use `vps`). |
| `service.version` | The short git SHA of the deployed build. Never `local`, `unknown` or `latest` in prod. A third-party image reports its own release. |
| `deployment.environment.name` | Exactly `prod` or `dev`. Not `production`, `development`, `staging` or `test`. The old key `deployment.environment` is deprecated (semantic conventions 1.45); the gateway keeps it in step, apps should stop sending it. |
| `host.name` | The machine: `vps`, `mini`, `homelab`, `home`, `macbook`. Never a container ID; that belongs in `container.id`. Browser and phone code leaves it unset. |
| Signals | Every service sends traces and OTLP logs, and every log record has a non-empty `Body`. |
| Custom metrics | Names are prefixed with the namespace (`fpp.room.count`). |
| Client addresses | No visitor or client address is stored in a span attribute or a log body. The gateway enforces this on `:4319` only, for the fields `transform/scrub` names ("Gateway normalisation"). |

**Where each rule is enforced.** Apps set what they can; the ClickStack gateway corrects what
it can reach, so a violation does not reach the tables ("Gateway normalisation", below).

| Rule | App side | Gateway (`clickstack/otel-custom.yaml`) |
|-|-|-|
| environment | `OTEL_RESOURCE_ATTRIBUTES=...,deployment.environment.name=prod` in the service's compose env | `production`→`prod`, any other value besides `prod`/`dev` (`development`, `test`, `staging`, `latest`)→`dev` on both keys; missing `.name` copied from the old key |
| host | nothing | `:4319`: `host.name=vps`, a container-ID-looking value moves to `container.id`. Authed tier: the container ID moves to `container.id`, `host.name` is dropped |
| namespace, version | `OTEL_RESOURCE_ATTRIBUTES=service.namespace=<product>`; version baked at build | not touched (a wrong version is the app's bug) |

Set `OTEL_SERVICE_NAME` and `OTEL_RESOURCE_ATTRIBUTES` in the compose env of a VPS service whose
SDK reads them (Node `NodeSDK`, Python `Resource.create`, Go SDKs, Traefik). An app that builds its resource in code and ignores the variable (fpp-server,
email-gateway, shutterflow-key-broker, shutterflow-share) is not patched around here: the violation is in the registry
`notes` and filed as a signal on its repo. Confirm after any change that rows actually carry
the attributes (see Verification commands); an SDK that ignores the variable fails silently.

## Telemetry lint

`make telemetry-lint` holds the registry (`observability/services.yaml`) and the contract above against what prod
ClickHouse actually received, and runs three standing queries. It is the factory's one findings probe
(`project.yaml` → `hygiene.probes`, target `make findings`): each finding files in the repo that owns its subject.

- **Reads.** ClickHouse through `ssh vps` → `docker exec clickstack clickhouse-client` (Tailscale SSH, no 1Password
  prompt on the mini): each query has a `LIMIT` and a time filter on the partition column (`TimestampTime` for
  `otel_logs` and `hyperdx_sessions`, `Timestamp` for `otel_traces`, `TimeUnix` for `otel_metrics_*`). 7 days for
  existence, silence and a version's first appearance, 24 hours for the rest (the standard names included), 10 minutes
  for the `uptime` rule.
  `pg_stat_user_tables` in a read-only session on the VPS container (same ssh) and on every database of the mini's
  server over its socket, so the lint runs on the mini (`PG_DEV_BIN`'s `psql -h /tmp`; `TELEMETRY_LINT_PSQL` replaces it). The drift rule
  reads the HyperDX REST API with the agent key from `secrets-run` (offline cache) or `HYPERDX_PROD_ACCESS_KEY`.
  `TELEMETRY_LINT_SSH` replaces `ssh vps`. Counts and names only: no row of a table, no log body, no query text, and
  a path segment that looks like a value is printed as `{value}`.
- **Output.** One line per finding in the factory's format (software-factory `docs/hygiene.md`, "A probe that finds
  many things"), then the skipped findings with their reasons and a summary table:

  ```
  FACTORY-FINDING {"key":"volume.<service>.traces","repo":"<repo>","figure":{"value":9394,"unit":"rows/24h"},"fixed":{"op":"<=","value":3000},"evidence":"volume <service>: 9394 traces rows in 24 h, ceiling 3000/day"}
  ```

  The key is `<rule>.<service>[.<subject>]` (`seq-scan.<server>.<table>`), stable between runs; the repo is the registry's
  `repo`, and `vps` for a service with none. A finding heals when a later run no longer prints it.
- **Exit.** The script exits 0 clean, 1 on findings, 2 when prod could not be read (a probe error, not a verdict: no
  finding line is printed). `make telemetry-lint` shows 1 and 2 as a failed recipe. `make findings` (`--probe`) exits
  0 on findings, because the factory reads finding lines only from a probe that succeeded.
- **Cap.** The factory files at most 3 probe findings per weekly pass; the rest wait, so a large first run spreads
  over weeks.
- **Not Weaver.** OpenTelemetry Weaver (`registry check`, `live-check`) was considered and left out: at about 30
  services a SQL lint against live data covers the need without a schema toolchain.

| Rule | Finding when (last 24 h unless stated) | Fixed when |
|-|-|-|
| `unregistered` | a `service.name` emitted in 7 days that is not in the registry (add it in the change that makes it emit) | 0 rows in 7 d |
| `silent` | a signal the registry expects has no rows for more than 24 h (or none in 7 d) | newest row ≤ 24 h old |
| `environment` | `deployment.environment.name` is missing, not `prod`/`dev`, or differs from the registry's `env` | 0 rows; for `host: client`, share ≤ 1 % (a cached browser bundle outlives its fix) |
| `namespace` | `service.namespace` is missing | 0 rows |
| `version` | `service.version` is missing or `local`, `dev`, `unknown`, `latest`, `0.0.0`, on a `prod` service | 0 rows; for `host: client`, share ≤ 1 % |
| `host` | `host.name` is missing or a 12–64 character hex string (a container ID); skipped for registry `host: client` | 0 rows |
| `body-empty` | more than 1 % of a service's log records have an empty `Body` | share ≤ 1 % |
| `untraced-logs` | the share of logs without a `TraceId` is above `budget.untraced_logs` | share ≤ ceiling |
| `volume` | rows in 24 h of a signal are above `budget.<signal>` | rows ≤ ceiling |
| `standard-names` | a service marked `standard: basalt-server` has no server span named `{METHOD} {route}` (equal to its `http.request.method` and `http.route`), or no `process.uptime` gauge ("Standard defaults") | ≥ 1 of each |
| `drift` | an alert or dashboard exists in prod but not in `observability/`, or the reverse (names compared; those tagged for another repo, `agw`, are left out as in `hyperdx-export`). Fix with `make hyperdx-export` or `make hyperdx-apply`, so it has no registry switch | 0 |
| `route-name` | a server span of a `standard: basalt-server` service is not named `{METHOD} {route template}` (the template of `http.route` where set), or holds a raw value (number, UUID, long token, query string). A method alone is accepted for an unmatched request (404, 405) | 0 spans |
| `uptime` | a `standard: basalt-server` service has no `process.uptime` sample in the last 10 minutes | ≥ 1 sample |
| `error-class` | standing query, below | spans ≤ `budget.error_spans` (default 0) |
| `seq-scan` | standing query, below | ≤ 100 scans a day |
| `route-share` | standing query, below | share ≤ 0.5 |
| `alert-error` | an alert evaluation failed in the last 7 days, its delivery (`WEBHOOK_ERROR`) or its query: one finding per alert with the error types and counts, never the message (it can name a host) | 0 errors in 7 d |

`alert-error` reads the store's history (`alerthistories`, kept 30 days) over the same ssh door (`docker exec clickstack
mongo`, read only), not the alert's `executionErrors`: every evaluation overwrites that field, so it is empty again once
the alert is OK, and the lint runs weekly. An alert deleted since is left out.

Retired registry entries are skipped by every rule. A violation shows for up to 24 h after its fix shipped, until the old rows
leave the window.

### Standing queries

- **`error-class`**: spans with status `Error` in the last 24 h that did not start in the 30 minutes after any
  `service.version` of their service first appeared (a deploy). The class is the exception type, else the HTTP status,
  gRPC status or `error.type`. One finding per service: the count, the three largest classes and one span name.
  A registry entry may name an external upstream (`upstreams`, "Silencing a rule"): its 5xx are left out while they
  stay at or below the tolerated share. A finding fires only when the remaining count exceeds the service's
  `budget.error_spans`.
- **`seq-scan`**: a table of at least 1,000 rows, scanned in the last day, whose sequential scans read 500 rows or more
  on average and run more than **100 times a day**. The rate is measured against this host's newest reading at least a
  day old (`~/.local/state/telemetry-lint/scans.json`), so a fixed table drops out within two weekly passes; without a
  reading it is the average since the server's statistics were reset. The owner is the database's or schema's product:
  `postgres.owners` in the registry, else a service of that name; no match is `vps`.
- **`route-share`**: one route holds more than half of a service's server spans in 24 h, for a service with at least
  100 of them (health checks are not traced, so a dominant route is real work or a poll). A span name without a path
  (a proxy's `GET`) names no route.

### Silencing a rule

Never edit the script. Say it in the service's registry entry:

| Field | Effect |
|-|-|
| `ignore: { <rule>: "<reason>" }` | that rule stays quiet for that service and the run prints `skipped …` with the reason; the reason is required (a test checks the rule name and that a reason exists) |
| `postgres: { ignore: { "<vps\|mini>:<database.>schema.table": "<reason>" } }` | the same for one table of `seq-scan` (the VPS server has no database part) |
| `upstreams: { <server.address>: { max_error_share: 0.2, reason: "<why>" } }` | `error-class` leaves out that service's client spans with that `server.address` and an HTTP 5xx status while all such spans are at most `max_error_share` (above 0, below 1) of its client spans to that address in the last 24 h (the share counts the deploy minutes too). Above the share every one counts. A 4xx, a 5xx from another address and the service's own error spans always count. The run prints `skipped error-class …` with what it left out; both keys are required |
| `expected: none` or `expected: [logs]` | which `signals` must not go silent; `none` for intermittent emitters (a job that logs once per deploy) and for services that by design emit nothing (`signals: []`) |
| `budget: { traces, logs, metrics, untraced_logs }` | the ceilings: rows per day per signal, and the largest untraced share (0–1). A key left out is no check, so a new service is unchecked until it has one |
| `budget: { error_spans: 2 }` | nonnegative integer ceiling for `error-class` spans per 24 h, after deploy and named-upstream exclusions. Omit it to keep the default of zero. Use it for services that relay third-party failures not covered by `upstreams`; all remaining errors count toward the ceiling, including the service's own errors |

A ceiling is a number a person sets in the registry. The first ones were set on 2026-11-17 at 3× the 7-day daily average
with a floor of 100 rows (`host-agent` and `host-probe`, deployed 2026-11-14, from the 24 h rate). `python3 scripts/telemetry-lint.py
--seed-budgets` prints the same numbers from live data as a starting point for a new service. A ceiling that a real,
wanted growth exceeds is raised in the same change that causes the growth.

## Standard defaults

Every server built on `basalt-server` emits the same names, so one template serves all of them. A registry entry marked
`standard: basalt-server` gets one dashboard and three alerts, generated by `scripts/gen-standard-observability.py` from
`observability/templates/basalt-server.json` and committed. argo-api (issue 4576), iris-server (issue 4627), mail-core (issue 7437), finances (plan row ab-fin-alerts), fpp-api (issue 9351) and home-hub (issue 11239) are marked; a server is marked in
the change that adopts the standard, once it emits the names.

| Generated | Name | File |
|-|-|-|
| Dashboard | `<service> (standard)` | `dashboards/<service>-standard.json` |
| Error burst: 3 or more error spans (any kind, so a failed job or call counts) or 5xx in 15 min (`error_scope: inbound`: failed traces instead of spans, outbound client spans left out) | `<service> errors >= 3 (15m)` | `alerts/<service>-errors-3-15m.json` |
| Silence: no `process.uptime` sample in two 5 min windows | `<service> silent (10m)` | `alerts/<service>-silent-10m.json` |
| Event-loop stall: the max of `basalt.event_loop.lag` above 250 ms in three 15 min windows in a row (a wedged loop, not one GC pause) | `<service> event loop lag > 250ms (30m)` | `alerts/<service>-event-loop-lag-250ms-30m.json` |

An entry may set `error_scope: logs` (ERROR/FATAL logs, plus the events in `error_events`), `error_threshold` and `error_window` for the error burst; `fpp-api` alerts on one in `1h`, so its file is `alerts/fpp-api-errors-1-1h.json`.

The dashboard shows requests per minute, error rate, p95 by route, the slowest database statements, job runs, uptime and
the event-loop lag tile. The three alerts read the errors, samples and event-loop tiles. Every tile filters on `service.name` and the entry's `env`. The request and p95 tiles also leave out `HeadlessChrome` (`user_agent.name`): screenshot runs, two thirds of argo-api's server spans in one week. Error tiles and alerts keep all traffic, so a failing screenshot still counts. argo-api, mail-core and iris-server set `error_scope: inbound` (iris-server because one failed memo marks three spans of its one trace; mail-core since 2026-12-24: one failed Gmail pass wrote 7 error spans in 2 traces and paged the span-counting alert): their burst alerts count traces with a matching span (one failed job run marks several nested spans) and leave out their outbound client spans, so a third-party failure it calls (TickTick 500s, 2026-12-21) stays in traces and in the `Argo API` dashboard's dependency table, not in the burst alert. The `argo-api TickTick 5xx >= 2 (1h)` alert counts the TickTick reads' own 5xx (argo's server spans, when no last good answer existed); the 3-in-15-minutes burst is never reached by them, so it has its own.

| The template reads | From a server |
|-|-|
| requests, error rate, p95 by route | server spans named `{METHOD} {route template}`; the error status on a 5xx |
| slowest database statements | client spans with `db.system.name` (or `db.system`), text from `db.query.text` (or `db.statement`); empty for a server that sends no query spans |
| job runs | spans named `job.<name>` |
| uptime, silence | the gauge `process.uptime`, once a minute |
| event-loop lag | the gauge `basalt.event_loop.lag`, once a minute |

**Mark a service** (it already emits: `make telemetry-lint` reports `standard-names` otherwise):

1. Add `standard: basalt-server` to its entry and run `make gen-standard`. A hand-written file or alert with a generated
   name stops the run: delete it and its tile on `Apps — Errors` in the same change.
2. `make hyperdx-apply ENV=prod` (`make deploy` never applies dashboards or alerts).
3. A new alert name is placed on its first fire when it contains a project name (`argo-api`, `iris-server`). Any other name needs a door route: `factory door route-set --source hyperdx --monitor "<name>" --repo <repo> --issue <id>`, set by the owner or a lead (`python3 scripts/gen-standard-observability.py
   --routes` prints the commands). Until a route is set the alert files nothing in the service's repo.

**Changes go into the template**, never into a generated file or the HyperDX UI: `make check` runs
`gen-standard-check`, `hyperdx-export` skips what carries the tag `generated`, and the next `apply` overwrites a UI edit
(it keeps the live tile ids, so the alerts and their state survive). Unmarking a service removes its files on the next
`make gen-standard`; delete the dashboard and alerts in HyperDX too, with `make hyperdx-delete` (`apply` has no delete, and
the lint's `drift` rule reports them).

## ClickStack custom config — merge semantics

ClickStack supports merging a custom collector config:

```yaml
# compose.monitoring.yml — clickstack service
environment:
  CUSTOM_OTELCOL_CONFIG_FILE: /etc/otelcol-contrib/custom.config.yaml
volumes:
  - ./clickstack/otel-custom.yaml:/etc/otelcol-contrib/custom.config.yaml:ro
```

**Critical constraint**: the merge **cannot change the receivers or exporters** of the
pipelines ClickStack defines. Its OpAMP remote config is applied on top of the local files and
sets those two lists; the local files only supply the pipelines' `processors:`. Concretely,
this fails:

```yaml
# DOES NOT WORK — base `traces` pipeline keeps its original receivers list,
# this declaration is silently ignored.
service:
  pipelines:
    traces:
      receivers: [otlp/hyperdx, otlp/internal]
```

What does work: defining **parallel** pipelines that target the same downstream
exporters:

```yaml
# clickstack/otel-custom.yaml — applied form
receivers:
  otlp/internal:
    protocols:
      http:
        endpoint: 0.0.0.0:4319

service:
  pipelines:
    traces/internal:
      receivers: [otlp/internal]
      processors: [memory_limiter, batch]
      exporters: [clickhouse]
    logs/in-internal:
      receivers: [otlp/internal]
      exporters: [routing/logs]
    metrics/internal:
      receivers: [otlp/internal]
      processors: [memory_limiter, batch]
      exporters: [clickhouse]
```

**What does work on a base pipeline: `processors:`.** The base `config.yaml` declares the
`processors:` lists of `traces`, `metrics`, `logs/out-default` and `logs/out-rrweb`, and the remote config
deliberately leaves them alone so a custom file can replace them (upstream
[ClickStack#2351](https://github.com/ClickHouse/ClickStack/pull/2351)). That is how the
normalisation below reaches the authed pipelines. `logs/in` has no processors in the base, so a
list can be added to it. A replaced list must repeat the base processors it still wants, so
re-read `/etc/otelcol-contrib/config.yaml` on every ClickStack bump.

Verify the merged result inside the container:

```bash
docker exec clickstack cat /etc/otel/supervisor-data/effective.yaml | grep -A 6 "traces"
```

## Gateway normalisation

`clickstack/otel-custom.yaml` runs four `transform` processors and a `filter` (`filter/polling`) (three are OTTL on the resource,
so one statement list serves traces, metrics and logs; `transform/scrub` edits spans and log bodies). `transform` is beta upstream for all three
signals; the schema processor is alpha and not used. The bundled collector (0.155) ships
`transform`, `resource`, `attributes` and `filter`; check with
`docker exec clickstack /otelcontribcol components` after a bump.

| Processor | On | Does |
|-|-|-|
| `transform/env` | every pipeline | `production`→`prod`, any other value besides `prod`/`dev`→`dev` on `deployment.environment` and `deployment.environment.name`; copies the old key into `.name` when `.name` is missing |
| `transform/internal` | `:4319` pipelines (`*/internal`) | container-ID-looking `host.name` (12–64 hex) → `container.id`; `host.name` = `${TELEMETRY_HOST_NAME:-vps}` (everything on the docker bridge runs on this VPS; the dev stack sets `mini`), except a `webjs` (browser SDK) resource, which loses it |
| `transform/authed` | the base `traces`, `metrics`, `logs/in` pipelines | container-ID-looking `host.name` → `container.id`, `host.name` dropped; for `otelcol-hyperdx` and `clickhouse` (nothing else sets their resource) `host.name`, `service.namespace=vps`, `deployment.environment.name` are stamped, and `clickhouse` also gets `service.version=${TELEMETRY_VERSION}` (the ClickStack tag, set beside the image in `compose.monitoring.yml`) | A `webjs` (browser SDK) resource loses `host.name`: the host agent that relays it stamps its own name.
| `transform/scrub` | `traces/internal`, `logs/in-internal` | deletes the span attributes `http.client_ip` and `net.sock.peer.addr`; a log body's `client_ip="..."` → `client_ip="redacted"` (not a hash: an IPv4 hash is reversible by enumeration). Only those names, and only a string body: a map body passes through. `error_mode: propagate`: a failing statement drops the batch instead of storing it unredacted |
| `filter/polling` | `traces/internal` | drops Traefik's own Docker-provider polls of `socket-proxy` (client spans with no parent, `server.address` socket-proxy) unless the status is Error; the bundled collector (v0.165.0) ships `filter` |

`logs/in` runs before the routing connector, so session replay (`hyperdx_sessions`) is
normalised too. `session.id` handling of the base pipelines (`transform/session_id`) is kept in
the replaced `traces` list. What the gateway cannot reach: nothing on a pipeline today; what it
chooses not to touch is `service.namespace` and `service.version` of an app (the app's fix); the two services above are the exception.

Both keys are kept (`deployment.environment` is rewritten, not removed) so queries on the old
key keep working. The dashboards and alerts in `observability/` filter on neither.

## How each component is wired

### Traefik (`compose.networking.yml` + `traefik/traefik.yml`)

```yaml
# traefik/traefik.yml — static config
tracing:
  otlp:
    http:
      endpoint: http://clickstack:4319    # unauthed internal port
  serviceName: traefik
```

Traefik must be on `monitoring-net` (already wired). One trace per inbound
request hitting any router: no `sampleRate` (default 1.0), because the sampler is parent-based and backends that honour it would drop the same requests. A router that must not be traced opts out with the label `traefik.http.routers.<name>.observability.tracing=false`: the OTLP ingest router does (`compose.monitoring.yml`, most of the edge's requests), as do shutterflow's `shutterflow-links` and `shutterflow-custom` routers (`apps/shutterflow/compose.yml`).
Traefik exports no metrics: nothing read them, so its per-backend request counts (`traefik_service_*`) are not stored. A router with tracing off therefore has no stored request count at all. Its Docker-provider polls of `socket-proxy` are traced as parentless client spans; `filter/polling` (below) drops them unless they failed.

### Backend services (email-gateway as canonical example)

```yaml
# apps/email-gateway/compose.yml
environment:
  OTEL_EXPORTER_OTLP_ENDPOINT: http://clickstack:4319
  OTEL_SERVICE_NAME: email-gateway
```

email-gateway builds its resource in code: `service.namespace` is fixed and `deployment.environment.name` comes from `APP_ENV` (else `prod` under `NODE_ENV=production`), so it reads no `OTEL_RESOURCE_ATTRIBUTES`.

No `OTEL_EXPORTER_OTLP_HEADERS`. The SDK in the app (typically
`@opentelemetry/sdk-node`) appends `/v1/traces` and `/v1/logs` to the endpoint.

### Third-party containers (imgproxy as canonical example)

An off-the-shelf image may honour the standard `OTEL_*` vars for *where* to send
telemetry while keeping its own flag for *whether* to send any. imgproxy is
exactly this — v4 dropped `IMGPROXY_OPEN_TELEMETRY_{ENDPOINT,PROTOCOL}` in
favour of `OTEL_*`, but kept the enable flags:

```yaml
# apps/imgproxy/compose.yml
environment:
  IMGPROXY_OPEN_TELEMETRY_ENABLE: "true"          # without this, the rest is inert
  IMGPROXY_OPEN_TELEMETRY_ENABLE_METRICS: "true"
  IMGPROXY_OPEN_TELEMETRY_ENABLE_LOGS: "true"
  OTEL_EXPORTER_OTLP_ENDPOINT: http://clickstack:4319
  OTEL_EXPORTER_OTLP_PROTOCOL: http/protobuf
  OTEL_SERVICE_NAME: imgproxy
  OTEL_RESOURCE_ATTRIBUTES: service.namespace=vps,deployment.environment.name=prod
```

Setting only the `OTEL_*` vars produces no error and no data — the service
starts happily and exports nothing. **Always confirm at the container's own
startup line rather than assuming**, then confirm rows actually land:

```
msg="OpenTelemetry monitoring" enabled=true logs=true metrics=true
```

### Browser-side SPAs

Browser SDKs cannot reach `:4319` (no public route). They go through Traefik's
public path to `:4318`:

```
Browser → <app>.${DOMAIN}/v1/traces → Traefik → clickstack-otel@docker → clickstack:4318
                                                                          (authed)
```

Routing labels on the app's frontend container (no SPA on this VPS uses them
today; Argo's dashboard, the former example, now runs on the mini and relays
browser OTLP to the authed tier itself):

```yaml
- "traefik.http.routers.<app>-otel-traces.rule=Host(`<app>.${DOMAIN}`) && Path(`/v1/traces`)"
- "traefik.http.routers.<app>-otel-traces.service=clickstack-otel@docker"
- "traefik.http.routers.<app>-otel-logs.rule=Host(`<app>.${DOMAIN}`) && Path(`/v1/logs`)"
- "traefik.http.routers.<app>-otel-logs.service=clickstack-otel@docker"
```

The browser SDK needs the ingestion key in its bundle (`VITE_HYPERDX_API_KEY`
for Vite, etc.). This is **public-by-design** — same pattern as Sentry DSN,
Datadog client token, PostHog public key.

The key lives at `op://vps/argo/HYPERDX_API_KEY_PROD`, in 1Password only: it is not copied to the GitHub
repos. A build on the mini reads it from there, as argo's `scripts/deploy.sh` does (`secrets-run read`).

## Adding a new service that exports OTLP

### Backend container on monitoring-net

1. Add the service to `observability/services.yaml` (name, namespace, host, env, repo, signals).
2. Add it to `monitoring-net` in its compose service block.
3. Set the env vars (contract: [Telemetry contract](#telemetry-contract)):
   ```yaml
   OTEL_EXPORTER_OTLP_ENDPOINT: http://clickstack:4319
   OTEL_SERVICE_NAME: <product>-<role>
   OTEL_RESOURCE_ATTRIBUTES: service.namespace=<product>,deployment.environment.name=prod
   ```
4. Wire your app's OTel SDK to honor them (standard for `@opentelemetry/sdk-node`, Python, Go, etc.)
   and bake the short git SHA into `service.version` at build time.

No auth wiring, no secrets.

### Frontend SPA with browser ingest

1. Add the four Traefik routers + auth on the SPA's compose service:
   ```yaml
   - "traefik.http.routers.<app>-otel-traces.rule=Host(`<app>.${DOMAIN}`) && Path(`/v1/traces`)"
   - "traefik.http.routers.<app>-otel-traces.entrypoints=websecure"
   - "traefik.http.routers.<app>-otel-traces.tls.certresolver=letsencrypt"
   - "traefik.http.routers.<app>-otel-traces.priority=200"
   - "traefik.http.routers.<app>-otel-traces.service=clickstack-otel@docker"
   - (same four for /v1/logs)
   ```
2. In your build on the mini, read the public ingestion key from 1Password
   (`secrets-run read op://vps/argo/HYPERDX_API_KEY_PROD`) and pass it to the bundler (e.g.
   `VITE_HYPERDX_API_KEY=...`), as argo's `scripts/deploy.sh` does
3. SDK init: point `url` at `window.location.origin` (same-origin, no CORS preflight)

### Cross-host (homelab → VPS)

Use the public path: `https://otel.${DOMAIN}/v1/traces` with `Authorization: <ingestion-key>`.
Same key, same threat model as browser ingest.

## Verification commands

```bash
# Recent spans by service
echo "SELECT ServiceName, count() AS spans FROM default.otel_traces \
      WHERE Timestamp > now() - INTERVAL 5 MINUTE GROUP BY ServiceName \
      ORDER BY spans DESC FORMAT PrettyCompact" \
  | docker exec -i clickstack clickhouse-client

# Receiver-level counters (acceptance vs refusal)
docker exec clickstack curl -s localhost:8888/metrics | \
  grep -E "otelcol_receiver_(accepted|refused|failed)_(spans|metric|log)"

# Normalisation check: nothing outside {prod, dev}, nothing but vps behind :4319
echo "SELECT ResourceAttributes['deployment.environment.name'] e, count() FROM default.otel_traces \
      WHERE Timestamp > now() - INTERVAL 1 HOUR GROUP BY e FORMAT PrettyCompact" \
  | docker exec -i clickstack clickhouse-client

# Live merged collector config
docker exec clickstack cat /etc/otel/supervisor-data/effective.yaml | less

# Probe the unauthed internal port from inside another monitoring-net container
docker exec <some-container-on-monitoring-net> sh -lc \
  'wget -qS --post-data="{}" --header="Content-Type:application/json" \
   http://clickstack:4319/v1/traces 2>&1 | head'
# Expected: HTTP/1.1 400 Bad Request (empty body is invalid protobuf — but auth OK)

# Probe the authed public port — same body, with auth header
docker exec <container> sh -lc \
  'wget -qS --post-data="{}" --header="Content-Type:application/json" \
   --header="authorization:<key>" http://clickstack:4318/v1/traces 2>&1 | head'
# Without the auth header you get 401.
```

## Key rotation

The HyperDX ingestion key (`op://vps/argo/HYPERDX_API_KEY_PROD`) is used by:
- Any frontend SPA whose build embeds it (currently: Argo's dashboard on the mini, built by `make deploy` in the argo repo)
- Any cross-host service that sends OTLP to the public ingress (currently: none on VPS)

To rotate:

```bash
op item edit "argo" "HYPERDX_API_KEY_PROD=<new-value>" --account tkrumm
cd ~/SourceRoot/argo && make deploy   # on the mini: rebuilds the dashboard with the new key
# Repeat the rebuild for any other frontend that embeds the key.
```

Internal services on `:4319` don't need rotation — they don't use the key.

## Agent access — MCP + REST

Agents (Claude Code sessions and the `otel` skill) reach ClickStack over two
HTTP surfaces, both proxied by the HyperDX UI container and both authenticated
with a HyperDX **user access key** — not the OTLP ingestion key above, a
different credential with a different threat model (see "Two credentials"
below).

### The two URLs

| Surface | URL | Shape |
|-|-|-|
| MCP (agent tools) | `<base>/api/mcp` | `POST`, stateless Streamable HTTP. Reply is SSE (`event: message` / `data: {json}`), even for a single request/response. |
| REST v2 | `<base>/api/api/v2/{dashboards,alerts,webhooks,savedSearches,sources,connections,team}` | Plain JSON. The doubled `/api` is correct — the UI's `/api/*` proxy forwards into the HyperDX API, which itself mounts the external router at `/api/v2`. |

`<base>` is `https://hyperdx.${DOMAIN}` in prod (Tailscale-only DNS — reachable
from the VPS host itself and from any tailnet machine) and
`http://localhost:7707` in dev (`compose.dev.yml` publishes `8080→7707`).

Both headers on every call: `Authorization: Bearer <access key>`,
`Content-Type: application/json`. MCP additionally needs
`Accept: application/json, text/event-stream`.

### Two credentials, not one

| Credential | Scope | Where it lives | Who holds it |
|-|-|-|-|
| OTLP ingestion key (`HYPERDX_API_KEY`, rotation above) | write-only — accepts telemetry | public, embedded in frontend bundles | any browser |
| HyperDX **user access key** | full read/write on everything the user can see — dashboards, alerts, saved searches, MCP tools | `users.accessKey` in Mongo | one human, or one dedicated agent user |

The user access key is the same credential the HyperDX UI itself uses once
you're logged in — it is not a scoped API token. Handing it to an agent means
handing that agent the same power a logged-in human has.

### Why a dedicated agent user

The human's own HyperDX login is a real password behind a real login form —
screenshots, session cookies, and manual dashboard edits all go through it. An
agent needs the access key on disk (mini-cached, headless-readable) to call
MCP/REST unattended. Rather than cache the human's password-derived key
there, `make hyperdx-agent-setup` provisions a **second** HyperDX user
(`op://vps/clickstack/AGENT_EMAIL`) whose access key is a value **we** choose
(`AGENT_ACCESS_KEY`) — so the human's own credential never needs to leave
their session, and the agent's key can be rotated or revoked independently by
deleting/re-inviting the agent user.

### 1Password fields (prod, `vps` vault, item `clickstack`)

Create these **by hand** first — the VPS service account has no write
permission to 1Password:

| Field | Value |
|-|-|
| `AGENT_EMAIL` | `<agent-email, e.g. hyperdx-agent@jkrumm.com>` |
| `AGENT_PASSWORD` | 12-72 chars, upper + lower + digit + special (HyperDX's password policy) |
| `AGENT_ACCESS_KEY` | a uuid v4, lowercase |

### Setup / bootstrap targets

| Target | Env | What it does |
|-|-|-|
| `make hyperdx-agent-setup` | prod | Idempotent. Invites (if missing) `AGENT_EMAIL` via the team-setup-token flow, then forces its `accessKey` to `AGENT_ACCESS_KEY`. Ends with an MCP `initialize` smoke test. |
| `make hyperdx-dev-bootstrap` | dev | Idempotent. Ensures `~/.config/hyperdx/local.env` exists (generates `dev@hyperdx.test` + a policy-compliant password if missing), registers the first Mongo user if none exists, refreshes `HYPERDX_LOCAL_ACCESS_KEY` from Mongo. Same MCP smoke test against `http://localhost:7707`. |

Neither script ever prints a secret value — `hyperdx-agent-setup.sh` prints
`user ok` / `accessKey ok`; the dev script prints the same plus a
"generated"/"registered" line only the first time it runs.

### Dashboards as code

`make hyperdx-export ENV=<dev|prod>` and `make hyperdx-apply ENV=<dev|prod>`
wrap `scripts/hyperdx-sync.sh` over the REST v2 dashboards endpoint. Dashboards
live at `observability/dashboards/*.json` — see `observability/README.md` for
the full loop. In short: `export` pulls every dashboard down (ids/timestamps
stripped so files are env-portable), `apply` validates
(`POST /dashboards/validate`) then upserts **by dashboard name** (`PUT` if a
same-named dashboard exists in the target env, else `POST`). Files tagged `generated` come from
`make gen-standard` and are not exported ("Standard defaults").

### Alerts → ntfy

`make hyperdx-webhook-setup` (prod-only, idempotent) creates or updates a
HyperDX webhook named `ntfy alerts` (service `generic`) that POSTs to
`https://ntfy.<DOMAIN>/alerts` with `Authorization: Bearer` from
`op://common/ntfy/TOKEN` and a body template (alert name, state, value vs
threshold, window, link; static `Title`/`Priority`/`Tags` headers — HyperDX does not template
headers, and `{{body}}` carries escaped `\n`). Headers are write-only in HyperDX, so
every run PUTs. Run it once before applying any alert that notifies over ntfy —
alerts reference this webhook by **name**, not id. Watchtower and RollHook post to
the topic `updates` with the same token (`NTFY_TOKEN` in `.env.tpl`).

### Alert channels

Every alert in this directory lists exactly one `channel` in `channels` (HyperDX >= 2.36 takes 1–10; the singular
`channel` is just `channels[0]`): `Factory door`, the factory's alert door, which files an Issue in the repo its route names
(`factory door route`, kept in the factory's database, matched on the quoted name in HyperDX's alert title) and forwards an unsolved one after 30 minutes. The `ntfy alerts` webhook still exists
(`make hyperdx-webhook-setup`) but no alert uses it; add it back to an alert's `channels` for a direct push. A generic `Warden ingest` webhook used to
sit next to it until warden was switched off (2026-10-27); it was deleted from HyperDX and
the alert files. The `agw` dashboard and its alerts belong to agent-workflows
(`packages/hyperdx`, `make hyperdx-apply`); `export` skips the `agw` tag on dashboards
and alerts. `apply` always sends `channels` (+ the `channel` mirror):
a body with only `channel` would silently reduce an alert to one webhook.

### Per-app error alerts → factory Issues

Every app that sends telemetry, except the ones named under "Not covered" below, has an error alert (or several) on the
`Factory door` webhook, so an app's errors become an Issue in its own repo. The door's `hyperdx` source (one token, held in the `Factory door` webhook's headers) takes every alert;
the **repo comes from a door route**, not from the alert: with an alert's `name` set, HyperDX uses it verbatim as the
notification title, the door's monitor is that name, and `factory door route-set --source hyperdx --monitor "<name>" --repo
<repo>` (kept in the factory database; the owner, or a lead with `--issue`) sends it to a repo. The threshold is part of the name, so a threshold
change is a new monitor and needs a new route — rename and re-route together.

Tiles live on `Apps — Errors` (`observability/dashboards/apps-errors.json`), except `fpp browser errors`, which reuses the
`Browser errors` tile of the Free Planning Poker dashboard, the `argo-api p95` row, whose tile is on `Argo API`, and the rows marked `(standard template)` below, whose tiles are on the `<service> (standard)` dashboard. Apart from that latency row, each counts error spans (or error logs) over the alert window;
4xx are left out on purpose (imgproxy dead sources, bad signatures, scanners).

| Alert name (= door monitor) | Repo | Counts |
|-|-|-|
| `fpp server errors >= 3 (15m)` | free-planning-poker | fpp-server / fpp-analytics 5xx or error spans |
| `fpp browser errors >= 20 (1h)` | free-planning-poker | browser SDK error spans and `console.error` |
| `argo-dashboard browser errors >= 20 (1h)` | argo | argo-dashboard error spans and `console.error` |
| `mail-core errors >= 3 (15m)` | argo | mail-core 5xx or failed traces (standard template, `error_scope: inbound`) |
| `mail-core silent (10m)` | argo | no `process.uptime` sample in two 5 min windows (standard template) |
| `iris app errors >= 3 (1h)` | iris | iris-ios / iris-macos error logs |
| `imgproxy 5xx >= 3 (15m)` | vps | imgproxy HTTP 5xx |
| `shutterflow imgproxy 5xx >= 3 (15m)` | shutterflow | shutterflow-imgproxy(-small) HTTP 5xx |
| `shutterflow-share server errors >= 3 (15m)` | shutterflow | shutterflow-share 5xx or error spans |
| `email-gateway errors >= 3 (15m)` | email-gateway | email-gateway error spans |
| `rollhook error logs >= 1 (15m)` | rollhook | rollhook error logs, one alert per app and failure kind (line tile grouped by `deploy.service` and `deploy.failure.kind`) |
| `software-factory error logs >= 20 (15m)` | software-factory | software-factory error logs |
| `software-factory server errors >= 5 (1h)` | software-factory | server spans with status `Error` (a timed-out read answers 503 and logs only a warning); internal spans are not counted |
| `argo-api TickTick 5xx >= 2 (1h)` | argo | argo-api server spans of `GET /ticktick/*` answered 5xx (tile `TickTick reads 5xx (count, 1h alert)` on `Argo API`); 2 or more in an hour, the hourly maximum being 2 in 2026-12-14 to 22 |
| `argo-api p95 > 3s (15m)` | argo | p95 of argo-api server spans over 15 min above 3 s in two windows in a row, headless Chrome left out (tile on `Argo API`); `argo-api p95 > 10s (5m)` stays for stalls |

A service marked `standard: basalt-server` gets its three alerts from a template instead ("Standard defaults").

The older hand-written alerts (email-gateway ops, shutterflow ops, VPS edge/error logs, OTel ingest) keep their routes.
`VPS error logs` and the log tiles of `VPS — Overview` count `host.name = 'vps'` only: a service on the mini or a device needs its own alert here, or its errors alert nobody.
Not covered: `agw`, `agw-gateway`, `opencode` (tooling; their error spans carry no HTTP status and
sit at 5–6 % steady state), the error logs of `linewatch-app` and `agw-audio` (both on the mini, which `VPS error logs` no
longer counts), and `traefik` (the `VPS edge` alerts).
The `Edge p95 latency` tile and its alert leave out `cdn.shutterflow.app`: its requests are image renders, and one
visitor opening an uncached gallery holds the p95 at 3 to 8 s. A slow render alone no longer alerts. A 5xx that
imgproxy answers still does (`shutterflow imgproxy 5xx >= 3 (15m)`, both legs).

Alerts themselves are code too: the same `hyperdx-export`/`hyperdx-apply`
targets also cover `observability/alerts/*.json`, using the REST v2 `/alerts`
endpoint (source: `saved_search` or `tile`; threshold + thresholdType +
interval + a `channel: {type: "webhook", webhookId}`). Exported files swap
`dashboardId`/`tileId`/`savedSearchId`/`channel.webhookId` for
`dashboard`/`tile`/`savedSearch`/`channel.webhook` names, which `apply`
resolves back into the target env's ids — see `observability/README.md` for
the full loop and file shape.

Silence an alert either from the HyperDX UI (per-alert silence with an
expiry) or by writing a `silenced: {by, at, until}` block through the
`save_alert` MCP tool — REST v2's alert schema doesn't accept `silenced` on
write, so a silence set via MCP doesn't round-trip through
`hyperdx-export`/`hyperdx-apply` (by design: silences are operational state,
not desired configuration).

### Free Planning Poker v9 — fpp-api, fpp-room, fpp-site

Two dashboards. `Free Planning Poker v9` (`observability/dashboards/free-planning-poker-v9.json`, hand-written, separate from v1's `Free Planning Poker`) answers four questions in four rows, over the names in free-planning-poker `packages/telemetry/src/names.ts`. `fpp-api (standard)` is generated ("Standard defaults"): `fpp-api` is marked `standard: basalt-server`.

| Row | Tiles |
|-|-|
| Up: is it running? | `process.uptime`, `fpp.ws.connections.active`, `fpp.room.active` |
| Fast: do commands answer in time? | command p99, `fpp.command.duration` and `fpp.fanout.duration` at p50/p95/p99 |
| Used: is anybody playing? | room and seat events by `event.name`, browser connection changes |
| Broken: what fails? | sessions with a browser error, abnormal closes, errors by service, a search of errors and `fpp.room.lost` |

Metric labels are `build` plus fixed enums only, so every `groupBy` is a bounded attribute.

**Alerts**, all on `Factory door`, each with its door route to `free-planning-poker` (a lead sets one with `--issue`):

| Alert (= door monitor) | Fires when | Why this threshold |
|-|-|-|
| `fpp-api errors >= 1 (1h)` (generated) | one `ERROR`/`FATAL` log or one `fpp.room.lost` in an hour | The app records an error only for a server fault at a boundary. At this traffic a rate never fires, and a job that fails once an hour for weeks has to reach somebody |
| `fpp-api silent (10m)` (generated) | no `process.uptime` sample in two 5 min windows | The gauge arrives every 60 s. Sits beside the container healthcheck and the Kuma monitor on `/api/health` |
| `fpp-api event loop lag > 250ms (30m)` (generated) | `basalt.event_loop.lag` above 250 ms in three 15 min windows | A wedged loop, not one GC pause |
| `fpp-room errors in >= 2 sessions (1d)` | `fpp-room` or `fpp-site` error logs from 2 or more `session.id` in a day | One visitor's broken browser or extension is not a fault of the product; a second one is. 1d is HyperDX's longest interval, so it is evaluated once a day |
| `fpp-api command p99 > 250ms (15m)` | command p99 above 250 ms in two 15 min windows | ARCHITECTURE.md scale target: p99 under 100 ms; 250 ms is the next histogram bucket bound |
| `fpp-api abnormal closes >= 5 (15m)` | 5 or more closes with 1008, 1009, 1011 or 1013 | Expected codes are excluded: 1000, 1001, 4001-4005. 1008 and 1009 can be one misbehaving client, hence five, not one |

The handoff alert is gone: a drain records one sample per deploy and the counter export shows none of it (free-planning-poker plan row `ob-server-counters`), so it could not fire.

**fpp-room** sends uncaught errors, rejected promises and connection state changes as OTLP logs through `/api/otel` on fpp-api. **fpp-site** (the static site's pages with an island) sends the same way once free-planning-poker's `ob-browser-errors` ships; it is in the registry with `expected: none`.

Drill, 2026-11-22: with the threshold of the then silence alert raised to 1000 and the window count to 1, the alert went `ALERT` at the next 5 min boundary and back to `OK` after the file was restored and applied. A drill raises the threshold, never adds an alert (`hyperdx-apply` has no delete).

#### v1 items to remove at the cutover

Marked here, not removed. Remove them in the cutover change, after v1's containers are stopped; the exports of `make hyperdx-export` then drop the files.

| What | Where | Note |
|-|-|-|
| Dashboard `Free Planning Poker` | `observability/dashboards/free-planning-poker.json` | tiles on `fpp-server`, `fpp-analytics` and the v1 browser service `free-planning-poker` |
| Alert `fpp server errors >= 3 (15m)` | `observability/alerts/fpp-server-errors-3-15m.json`, its tile on `Apps — Errors` | remove the tile `fpp server errors (5xx or error spans; count)` too; remove its door route |
| Alert `fpp browser errors >= 20 (1h)` | `observability/alerts/fpp-browser-errors-20-1h.json` | uses the `Browser errors` tile of the v1 dashboard, so it goes first; remove its door route |
| Registry entries `fpp-server`, `fpp-analytics` | `observability/services.yaml` | set `status: retired` first, delete when their rows age out; the `fpp-analytics-updater` sidecar has no entry (it emits nothing) |
| Uptime Kuma monitors `FPP - Server - HTTP`, `FPP - Analytics - HTTP` | Kuma, table in `docs/deploy.md` → App health URLs and Kuma monitors | the `fpp` row there then points at the v9 hostname |
| Kuma push monitors for the analytics updater and the MariaDB backup | `UPTIME_KUMA_FPP_ANALYTICS_UPDATER_PUSH_URL`, `UPTIME_KUMA_FPP_BACKUP_PUSH_URL` (`README.md` → Secrets) | |
| MariaDB container and its backup cron | `apps/fpp/compose.yml`, `cron/fpp-mariadb-backup` | covered by the generic container alerts (`infra-container-*`) while it runs; no dedicated alert exists |
| Door routes of the two alerts above | factory database (owner) | |

### Deep-linking to a dashboard

`https://hyperdx.${DOMAIN}/dashboards/<id>?from=<epoch-ms>&to=<epoch-ms>&kiosk=true`
— `kiosk=true` hides the HyperDX chrome (useful when embedding a screenshot or
sharing a fixed time window). `<id>` comes from a dashboard's REST v2 `id`
field (`GET /api/api/v2/dashboards`).

## Host agent

`host-agent` and `host-probe` (`compose.monitoring.yml`) put the VPS's host and container metrics into ClickStack. Both run the same
image, a slim OpenTelemetry Collector built from `agent/manifest.yaml` with ocb (`agent/README.md`: why it is built, how to bump it,
how another machine runs it). Everything lands in `otel_metrics_*` with `host.name=vps`, `service.namespace=infra` and
`deployment.environment.name=prod`. The same two containers run on the homelab (homelab Issue 2092, 2026-11-18: `host.name=homelab`, containers and ICMP (`ping.*`) to the same three public resolvers, no `httpcheck.*`, no temperature because the 0.165.0 hostmetrics receiver has no hardware scraper) and `host-agent` on the mini; both send OTLP/HTTP to the authed tier `https://otel.<domain>` with the ingestion key, so the registry lists `host-agent` and `host-probe` once, with every host that runs them.

| Container | Network | Collects | Sends to |
|-|-|-|-|
| `host-agent` (`service.name=host-agent`) | host namespace | `system.*`: CPU (`utilization` per state), memory, load, swap, disk I/O, filesystem utilisation per mount, network I/O per interface, process counts, uptime | `http://127.0.0.1:4319` |
| `host-probe` (`service.name=host-probe`) | bridge | `container.*` through `socket-proxy-monitoring` (CPU, memory, restarts, health), `httpcheck.*` for the public sites, `ping.*` (loss, RTT) to two public resolvers on the VPS, three on the homelab | `http://clickstack:4319` |

**Why two containers.** The network scraper reads `/proc/net/dev`, which shows the namespace of the reading process: in a bridge
container `system.network.io` would be the container's own eth0. So `host-agent` shares the host namespace, and cannot resolve
`clickstack`; `compose.monitoring.yml` publishes ClickStack's unauthenticated :4319 on `127.0.0.1` for it (never a routable
interface). Unprivileged ICMP needs the `ping_group_range` Docker sets in a bridge container (the host has `1 0`, which turns it
off in the host namespace), and `docker_stats` reaches the read-only proxy by name, so `host-probe` stays on the bridge. The raw
Docker socket is mounted nowhere. `host-agent` has no capability, a read-only root filesystem and the host filesystem mounted
read-only; it needs the mount for filesystem and disk statistics.

**Deliberately off:** the per-process scraper (one series per process), `system.cpu.time` (the utilisation gauge replaces it),
per-container network and block I/O (the host half has both), per-interface series of `veth*`, `br-*` and `docker*`.

**Queue.** The exporter queue is on a volume (`host-agent-queue`, `host-probe-queue`) and retries never give up, so samples
collected while ClickStack is down arrive after it returns with the timestamps they were collected with. The exporter is a patched copy that also retries 5xx other than 501 (Cloudflare's 530 above all): `agent/README.md` → Patched exporter.

**Queue test (2026-11-17):** `docker stop clickstack` 19:41:03 → `docker start` 19:46:05 UTC. Afterwards `default.otel_metrics_gauge` held 40 `host-agent` rows in every minute of the gap (the same as before and after it) and 147–151 `host-probe` rows per minute (four fewer while the stopped `clickstack` container had no stats of its own): nothing was lost, and the rows carry the collection timestamps.

**Footprint** (measured 2026-11-17 on the VPS, one hour after start):

| | RSS after 1 h (peak, cgroup) | CPU over 1 h | Rows per day |
|-|-|-|-|
| `host-agent` | 27.6 MiB (24.1 MiB peak) | 10 s of CPU time, 0.27 % of one core | 57,600 gauge + 157,000 sum = 215,000 |
| `host-probe` | 34.9 MiB (34.0 MiB peak) | 19 s of CPU time, 0.51 % of one core | 221,000 gauge + 525,000 sum = 746,000 |

Both containers run with `mem_limit: 128m` (3.7 × the larger peak, which includes the catch-up after the five-minute ClickStack outage of the queue test) and a `memory_limiter` at 96 MiB; no OOM event. Together they add about 0.96 million rows a day to `otel_metrics_gauge` and `otel_metrics_sum` (the 25-minute window of 19:15 UTC, scaled), which at the measured 10 bytes per gauge row and 16 per sum row is about 13 MB a day and 0.4 GiB per 30 days, inside the metrics budget of the Retention table. `host-probe` is three quarters of it: `container.state.health.status` reports three states for each of the 22 containers with a healthcheck at every scrape (66 rows of 150). If the volume ever matters, that metric and `container.memory.usage.limit` are the first to drop.

### Infra alerts

All alerts are on `Infra — Hosts` (`observability/dashboards/infra-hosts.json`), go to the `Factory door` webhook, and each needs a door route
(`factory door route-set --source hyperdx --monitor "<name>" --repo vps`; `linewatch export silent` routes to `linewatch`). Until its route is set, an alert whose name holds no project name files nothing. Disk, memory, load, swap and container
alerts group by `host.name` (and mount or container name), so a host that starts reporting is alerted on without an edit: the homelab's `/`, `/mnt/hdd`, `/boot`, `/boot/efi` and `/mnt/transfer` are on the filesystem alert and its memory on the memory alert from the first sample. The one exception is the MacBook (`host.name=macbook`, the mini's agent, dotfiles `docs/host-agent.md`): it sleeps and travels, so the memory, filesystem, swap used and swap page-out tiles leave it out and it has no host-silent alert. The container tiles group by host and container name, since `cloudflared`, `dozzle` and `watchtower` run on both machines. The homelab's containers report no `container.state.health.status` series (none has a healthcheck), so `Infra container unhealthy` has nothing to say about it until one does.
The threshold is part of the name; changing one is a new monitor and needs a new route.

| Alert | Fires when | Window |
|-|-|-|
| `Infra filesystem >= 85% (15m)` | any mount of any host except the mini and the MacBook is at least 85 % full | 3 × 5 m |
| `Infra mini filesystem >= 90% (30m)` | any mount of the mini (in practice `/System/Volumes/Data`) is at least 90 % full | 6 × 5 m |
| `Infra memory >= 90% (15m)` | `system.memory.utilization` state `used` (without cache) at least 90 %, any host except the MacBook | 3 × 5 m |
| `Infra swap-out >= 100 MiB per 5m (15m)` | the swap pages written out (`system.paging.operations`, direction `page_out`, type `major`) in each of three consecutive 5 m windows, any host except the MacBook | 3 × 5 m |
| `Infra load5 per core >= 8 (30m)` | `system.cpu.load_average.5m` per core (tile `Load5 per core`) at least 8 on any host, for two consecutive 15 m windows | 2 × 15 m |
| `Infra container restarts >= 1 (15m)` | `container.restarts` increased | 15 m |
| `Infra container unhealthy >= 1 (10m)` | a container with a healthcheck reports `unhealthy` | 2 × 5 m |
| `<host> host silent < 1 sample (10m)` | no `system.cpu.utilization` sample of that host: `vps host silent`, `homelab host silent`, `mini host silent` | 2 × 5 m |
| `vps probe silent < 1 sample (10m)` | no `container.cpu.utilization` sample of host `vps`: `host-probe` is dead, and the two container alerts above read it, so they would stay green | 2 × 5 m |
| `homelab ping loss >= 20% (10m)` | the mean of `ping.loss.ratio` (unit `%`, percent of packets lost) over the three resolvers of host `homelab` is at least 20 % | 2 × 5 m |
| `homelab ping silent < 1 sample (10m)` | no `ping.loss.ratio` sample from host `homelab` (`host-probe`, one per resolver a minute) | 2 × 5 m |
| `linewatch export silent < 1 sample (30m)` | no `line.probe.sent` sample from `linewatch-app` (routes to `linewatch`, not here) | 30 m |
| `collector refused spans >= 1 (15m)` | `otelcol_receiver_refused_spans` of `otelcol-hyperdx` increased | 15 m |
| `collector refused log records >= 1 (15m)` | `otelcol_receiver_refused_log_records` increased | 15 m |
| `collector refused metric points >= 1 (15m)` | `otelcol_receiver_refused_metric_points` increased | 15 m |

The collector alerts read the receiver's *refused* counters because that is where the `memory_limiter` drops data silently; the exporter's `otelcol_exporter_send_failed_*` counters have no series until the first failure. The linewatch alert covers only the telemetry export behind the Argo Line page; the Uptime Kuma heartbeat stays the alert surface for the service itself.

The alerts above the load and mini host-silent rows were proved once on 2026-11-17: each threshold lowered until it fired, the Issue arrived at the door (`incident` on the route's Issue), the threshold restored and the state back to OK. The first firing at 19:05 UTC went nowhere: HyperDX 2.45 refuses a webhook whose host resolves to a private or CGNAT address, which the door's tailnet name does, so every alert since the 2.45 pin failed with `WEBHOOK_ERROR` in its `executionErrors`. `WEBHOOK_HOSTNAME_ALLOWLIST` on the clickstack service names the door host; if alerts stop arriving, read `executionErrors` first (`agw hdx rest /alerts/<id>`).

The load and mini host-silent alerts exist in prod and read OK; the thresholds are not lowered to fire them, and no host would have crossed them. The homelab's delivery path, which no alert had used yet, was proved on 2026-11-18 at 09:00 UTC by raising the threshold of `homelab host silent < 1 sample (10m)` to 1,000,000 for one minute: it went to ALERT with no `executionErrors`, the door filed an Issue in this repo (issue_2246, 8 samples against the line) and the threshold was restored to 1.

**Mini disk.** The mini has its own alert, "Infra mini filesystem >= 90% (30m)", on its 926 GiB Data volume. The generic 85 % tile leaves the mini out (`host.name NOT IN ('mini', 'macbook')`): on the mini, 85 % would have fired five times too often. On 21 December 2026 the owner saw the disk at 93 % before any alarm. Replayed over 14 days, 90 % for 30 minutes would have fired 39 minutes earlier, and once more on 22 December at 90.7 %. On 25 December the disk stood at 78 %. The mini's `devhost-health` monitor still fails at 93 %, the second, louder line. If the disk stands above 90 % for days again, the alert goes back to 93 %. Changing the threshold makes a new monitor, which needs a new door route. Below 90 %, read the trend on the `Filesystem utilisation: mini (%)` tile. Sweeps and what to cut are in `docs/disk.md` in dotfiles.

**Load is judged by saturation, not by the CI queue.** The VPS runs CI next to prod, and CI alone drives its load: on 2026-11-17 the load5 average was 27, 18, 23 and 24 on 12 cores in four consecutive hours (CPU idle 10 to 18 %), from the weatherorb runners' `pytest -n auto` and factory build steps, while the edge p50 stayed at 2 to 13 ms. The first alerts on `Load5 per core` (1.5, then 4, over 15 m) fired 18 times that day with nothing wrong, and the mini runs hot by design too (factory agents and builds). The line is therefore **8 per core for two consecutive 15 m windows**. The tile divides by a fixed core count per host (`mini` 12, `vps` 12, `homelab` 4: two series with a `where` and the formula `A / 12 + B / 4`), not by a count read from the data: the first version counted distinct `cpu` values of `system.cpu.utilization`, but the agent sends no per-core series, so the count was the number of CPU states (4 on the mini, 7 on the VPS, 6 on the homelab) and overstated the mini's load per core threefold. Issue 2276 was that fault: on 2026-11-18 at 12:00 the tile read 17 per core while the mini's load5 was 74 on 12 cores, 6.2 per core, with kernel memory pressure normal and swap flat (the host's snapshots). On the corrected tile from 2026-11-17 19:00 to 2026-11-18 12:30 UTC (15 m buckets) the VPS peaked at 2.9, the homelab at 0.7 and the mini at 6.4 (a compile storm of `rustc` and `node`, load 76), so the line, a load of 96 on a 12-core host, has not been reached. A heavy build that holds the mini above 8 for 30 minutes will page; if that happens without harm, raise the line (a new monitor, so a new route), do not remove the alert. A host with a different core count, or a new host, needs its count in the two series' `where` and in the formula; reading it from the data needs `system.cpu.logical.count` enabled in each host's agent config (three repos: this one, homelab, dotfiles), which no measured fault yet justifies. Prod is also protected by priority: every runner lives in `ghrunner.slice` with `CPUWeight=20` against `system.slice`'s 100 (`docs/gh-runner.md`).

**Swap is judged by activity (`Infra swap-out`) and by memory (`Infra memory >= 90%`), not by how full it is.** The VPS has 1.9 GiB of swap on 24 GiB of RAM; a CI burst fills it with cold pages and they stay (65 % median, 98 to 100 % for an hour on 2026-11-17). An `Infra swap used >= 99% (30m)` alert (swap exhausted) was added and fired on 2026-11-18 09:45 UTC (Issue 2252) with swap at 1904 of 1916 MiB, **17 GiB of RAM available, no page-in or page-out** (`vmstat` si/so 0) and memory pressure `some avg10` 3 %: a full swap with free RAM and no paging harms nothing. A tile alert cannot join swap with available memory, and a ratio cannot be raised above 100 %, so the alert is gone; `Swap used (%)` stays a tile for reading, and a swap that is exhausted while RAM runs out is caught by `Infra memory` and `Infra swap-out`. The homelab sits at 16 %. The old rule (8 GB used for 10 minutes) cannot be expressed here: the VPS swap is a fraction of that.

**The mini has no swap alerts.** Its host-agent (a darwin-arm64 build) sends `system.paging.*` series, but every value is zero: `system.paging.usage` 0 in each state, `system.paging.utilization` empty, `system.paging.operations` page-out 0 over 12 hours, so an alert on them would never fire or never be able to. The darwin build cannot report macOS swap, so the factory's own host loop covers the mini's swap.

A grouped alert cannot notice a host whose series vanished entirely, so **host silent is one alert per host**. To add one: in
`infra-hosts.json` copy the tile `host-agent samples: vps (10m silence alerts)` and change the host in its `where`; in
`observability/alerts` copy `vps-host-silent-1-sample-10m.json`, change the name (`<host> host silent < 1 sample (10m)`) and the
tile; add the host to `host-agent`'s `host` list in `observability/services.yaml`; `make hyperdx-apply ENV=prod`; `factory door route-set
--source hyperdx --monitor "<name>" --repo <repo>`; `make hyperdx-export ENV=prod` and commit. All three hosts have one.

**Against Beszel** (retired 2026-11-18; its agent is gone from the VPS and host and container metrics come from `host-agent` and `host-probe`): status → host silent, memory → memory, swap → swap-out, swap growth →
swap-out, disk → filesystem, load → load5 per core. Its CPU 80 % for 10 minutes was a digest, not an alert: it has a tile
(`CPU utilisation`) but no alert here.

### Docker metrics for the container alerts

`docker_stats` exposes both: `container.restarts` (a counter per container, from the Docker restart count) and `container.state.health.status` (one series per health state for each container that has a healthcheck, `unhealthy` is the alert). Containers without a healthcheck cannot be unhealthy here; a container that exited disappears from the list, which the `Running containers` tile shows and no alert covers.

### Verify

```bash
agw hdx query clickstack_query_tiles '{"dashboardId":"<Infra — Hosts id>","startTime":"<iso>","endTime":"<iso>"}'   # every tile returns rows
ssh vps 'docker logs --tail 20 host-agent; docker stats --no-stream host-agent host-probe'
```

## CI telemetry

GitHub Actions runs and jobs of every repo of the owner (hosted and self-hosted) land in ClickStack as `ci-poller` (namespace `ci`, host
`mini`). The dashboard is **CI — GitHub Actions** (`observability/dashboards/ci-github-actions.json`): runs, failures, run and job
duration, queue time and the VPS runners' busy share, per repo and per runner. A run appears one poll tick (60 s) after GitHub marks it
completed; the runs waiting and the runner load are sampled every tick.

**Why a poller.** The options were the contrib `githubreceiver` and a webhook into OTLP, or polling the REST API (researched 2026-11-17):

| Option | Verdict |
|-|-|
| `githubreceiver` webhook mode (runs and jobs to traces) | Alpha, and GitHub must POST to a public URL: a new public endpoint (HMAC only), plus one webhook per repo, because a personal account has no account-level hooks. Rejected |
| `githubreceiver` scraper mode | Repository, branch and pull-request metrics; no workflow runs, jobs or runner data. Not a CI source |
| In-workflow OTLP actions | A public OTLP endpoint and an edit in every workflow of every repo. Rejected |
| **Polling the REST API** | Outbound only, one token, no per-repo setup: a new repo shows up on its own. Chosen |

**How it runs.** `scripts/gh-actions-telemetry.py` (Python stdlib; tests in `scripts/test_gh_actions_telemetry.py`, part of `make check`) is one
poll tick. The LaunchAgent `com.jkrumm.vps-gh-actions-telemetry` (`launchd/`, registered in `mini-services.yaml`) runs it every minute through
`jobrun`, so a failed tick or a stopped schedule is graded and reaches Slack `#alerts`. It runs on the mini, not here, for one reason: the
GitHub credential (`op://mini/github/token`) is already in the mini's offline secret cache; the VPS holds no GitHub token and a new one is a portal
step. It sends OTLP/JSON to `https://otel.<domain>` (the authed tier) with the ingestion key. Secrets: `launchd/gh-actions-telemetry.env.tpl` (1Password refs,
read by `secrets-run`); nothing else is configured.

```bash
make gh-actions-launchd             # on the mini, from the MAIN checkout: install / reload the LaunchAgent
make gh-actions-telemetry-run       # one tick by hand, prints its counters
tail ~/Library/Logs/vps-gh-actions-telemetry.log
```

**What it reads.** Per tick: the owner's repos (cached 1 h), then each repo's `GET /actions/runs` with an ETag. An unchanged repo answers 304,
which GitHub does not count against the 5,000 requests per hour; a repo without runs is looked at again after 10 min, and its unchanged empty list is a 304 too. A completed run costs one
`/jobs` call, an in-progress run one per tick. A spent quota (the 5,000 requests per hour, shared by every token user) is a wait, not a failure: the tick makes no call until the reset (`rate_limited_until` in the state file), exits 0, and the next tick reads the runs that completed meanwhile. The gauges and the `ci.poll.repos` heartbeat pause too. The first tick backfills the last 24 h (50 runs per tick, so about ten ticks); the state file
(`~/.local/state/gh-actions-telemetry/state.json`) keeps which runs went out, and the span ids are derived from run and job ids. Delete the
state file to re-send 24 h (it duplicates rows: do not).

| Signal | Name | Attributes |
|-|-|-|
| Trace | one `run` span per workflow run (name: the workflow), a `job` span (started to completed) and a `queue` span (created to started) per job, same trace (a cancelled job no runner took: only its queue span, created to completed; a job carried into a later attempt: none) | `ci.kind` (`run`/`job`/`queue`), `vcs.repository.name`, `cicd.pipeline.name`, `cicd.pipeline.result`, `cicd.pipeline.task.name`, `cicd.pipeline.task.run.result`, `cicd.worker.name`, `ci.runner` (the runner's name, or `github-hosted`), `ci.runner.kind` (`self-hosted`/`hosted`), `vcs.ref.head.name`, run and job URLs. A failed run or job is an Error span, so the registry silences the `error-class` lint rule for `ci-poller` |
| Gauge | `ci.worker.busy` | `ci.runner.name`, `vcs.repository.name`: 1 while a job of an in-progress run sits on that self-hosted runner, else 0; no point while its repo's `/jobs` call fails. The busy share is its average |
| Gauge | `ci.pipeline.run.active` | `vcs.repository.name`, `cicd.pipeline.run.state` (`pending` = waiting for a runner, `executing`); one trailing 0 when a repo goes quiet |
| Gauge | `ci.poll.repos` | the number of repos polled: the poller's heartbeat |

Names follow the OpenTelemetry CI/CD and VCS conventions (`cicd.*`, `vcs.*`); the rest is `ci.*`. GitHub timestamps have one-second resolution, so a queue
time under a second reads 0 and a 1 s job rounds to 0 or 1.

**Limits.** GitHub does not list a self-hosted runner that has never run a job in the 24 h window, so it has no busy series until it does; the Admin
API for runners is not used because the token has no administration scope. A run that is re-run keeps one run id and gets one trace per attempt: an
attempt no tick saw complete is fetched by its number (one call for it, one for its jobs; only within the 24 h window), and a job carried over
into a later attempt has no spans there. A cancelled job that no runner took has only its queue span, up to the cancel. Steps are not emitted (about 13 per job; the job span covers them). The credential is the mini's push token,
used for GET only; a fine-grained token with Actions and Metadata read on all repos replaces the ref in `gh-actions-telemetry.env.tpl` without a code change.

**Verify.**

```bash
ssh vps 'docker exec clickstack clickhouse-client --query "SELECT SpanAttributes['"'"'ci.kind'"'"'] k, count() n, max(Timestamp) newest FROM default.otel_traces WHERE ServiceName='"'"'ci-poller'"'"' GROUP BY k"'
agw hdx query clickstack_query_tiles '{"dashboardId":"<CI — GitHub Actions id>","startTime":"<iso>","endTime":"<iso>"}'   # every tile returns rows
```

## Software factory capacity

The factory (repo software-factory, `service.name` `software-factory`, host `mini`) exports through `basalt-server`'s `startTelemetry` (software-factory adopted basalt-server 1.1.0 on 2026-12-03): OTLP/HTTP protobuf to the authed tier, one collection a minute. The capacity gauges are observable gauges, and that exporter selects delta temporality for observable gauges, so a collection sends the attribute sets it observed and a set that stops being observed ends its series. Queue reasons (`factory.queue.issues`) and step placement pairs (`factory.step.placements`) are observed every minute, 0 when idle, so they never gap; slot waits, their p90 and seats are present only while observed. `process.uptime` (no attributes) is one sample a minute, the silence signal. `factory.telemetry.dropped` is gone: a failed export is one line in the server's log (`telemetry: <signal> export failed: <HTTP status or error code>`, then `telemetry: <signal> export works again`). The dashboard is **Software factory capacity** (`observability/dashboards/software-factory-capacity.json`): queued Issues by reason, slot waits and their p90 and summed wait by repo, step placements by host and reason, leads per account (seats used), and the host load the admission gate read against its ceiling, to be read next to the **Infra — Hosts** and **CI — GitHub Actions** dashboards. Every series is a gauge that already carries its window in the value (waits and placements are counts over the last 5 min), so tiles take `max` or `avg` per bucket, never `sum`. HyperDX opens a dashboard at 15 minutes: set the picker to 1 h. No alerts on it (infra alerts: Issue 2099). Budget: 190,000 metrics rows a day, kept: 3x the 62,800 rows a day measured 2026-11-18 on the previous exporter. The first collection of the basalt build (after the 15:17 UTC restart on 2026-12-03) was 47 rows, about 67,700 a day, 36 % of the ceiling. A full measured day on the basalt build is still to count.

## Stopping ClickStack

ClickStack stops in order, so a stop or recreate no longer loses accepted telemetry. Loss on an unclean death is accepted.

Until 2026-12-26 the image's start script, as PID 1, handled no SIGTERM, so every stop ended in SIGKILL after 10 s. The collector kept answering 200, and the data held in its `batch` processor (up to 5 s) was lost, such as homelab's memory sample of 2026-12-25 07:37:41Z. ClickHouse and MongoDB shut down uncleanly.

Now `clickstack/stop-order.sh` is PID 1 (`entrypoint` in both compose files). On SIGTERM it stops the supervisor and collector first, which closes the receivers and writes the batch and exporter queue to ClickHouse, then stops ClickHouse and MongoDB. `stop_grace_period: 1m` covers both, and `docker logs clickstack` shows `clickstack-stop:` lines. A sender meeting the closed receivers gets a 502 or refused connection and retries.

On a ClickStack version bump, re-check that the image's entrypoint is still `["sh", "/etc/local/entry.sh"]`.

**Accepted loss.** Both queues are in memory. A collector that dies without a stop (OOM kill, crash, power loss, a host shutdown not waiting for the grace period) loses what it accepted and had not written, normally up to 5 s. A stop while ClickHouse refuses writes loses queued batches too. A persistent exporter queue would not cover the `batch` processor, and ClickStack's config merge does not let the custom file change the base exporters.

## Retention

Four tiers; ClickStack's default is 30 days for everything.

| Tables | TTL | Why |
|-|-|-|
| `otel_logs`, `otel_traces` (and their `*_rollup_*` tables) | 30 days | debugging window |
| `hyperdx_sessions` | 14 days | session replay is the largest table (2.6 of 6.1 GiB on 2026-11-17) and is only useful while a bug is fresh |
| `otel_metrics_gauge/sum/histogram/summary/exponential_histogram` | 400 days | host and line-quality history must outlive 30 days; all metrics tables together stay under 2 GiB per 30 days (measured 2026-11-17, when traefik was ~75 % of the rows; traefik has exported no metrics since the 2026-12-25 edge deploy) |

Two places have to agree. `compose.monitoring.yml` sets `HYPERDX_OTEL_EXPORTER_{LOGS,TRACES,SESSIONS,METRICS}_TTL`
(`30d`, `30d`, `14d`, `400d`), which ClickStack's schema migration applies **when it creates a
table**; existing tables keep their TTL. So a change is two steps: edit the compose env, then
alter the live tables (`HYPERDX_OTEL_EXPORTER_RECONCILE_TABLE_TTL=true` would do the second
step on every start, but it also lets a later, shorter value delete data without a review, so it
stays off):

```bash
docker exec clickstack clickhouse-client --multiquery --query "
  ALTER TABLE default.hyperdx_sessions MODIFY TTL TimestampTime + toIntervalDay(14);
  ALTER TABLE default.otel_metrics_gauge MODIFY TTL toDateTime(TimeUnix) + toIntervalDay(400);
  ALTER TABLE default.otel_metrics_sum MODIFY TTL toDateTime(TimeUnix) + toIntervalDay(400);
  ALTER TABLE default.otel_metrics_histogram MODIFY TTL toDateTime(TimeUnix) + toIntervalDay(400);
  ALTER TABLE default.otel_metrics_summary MODIFY TTL toDateTime(TimeUnix) + toIntervalDay(400);
  ALTER TABLE default.otel_metrics_exponential_histogram MODIFY TTL toDateTime(TimeUnix) + toIntervalDay(400)"
```

`MODIFY TTL` rewrites the existing parts (TTL materialisation), so run it off-peak. Check:
`SELECT name, engine_full FROM system.tables WHERE database = 'default'` and read the `TTL` clause. The tables
use `ttl_only_drop_parts = 1`: a part goes when its newest row expires.

## System log TTL — ClickHouse's own logs, not OTel data

`clickstack/system-log-ttl.xml` (mounted to
`/etc/clickhouse-server/config.d/`) caps `trace_log`, `part_log`, `query_log`,
`metric_log`, `asynchronous_metric_log`, `processors_profile_log`,
`opentelemetry_span_log` and `query_views_log` at 7
days (`<ttl>event_date + INTERVAL 7 DAY DELETE</ttl>`; `opentelemetry_span_log` puts the same clause inside its `<engine>`, because the default config gives it one and ClickHouse rejects a `<ttl>` beside it). These are ClickHouse's
internal diagnostic logs and ship with no TTL at all — unrelated to the OTel
data (`otel_*`/`hyperdx_*` tables), whose retention is tiered (next section).

**Why it regrows without this**: applying (or changing) a system-log table's
config renames the existing table aside to a numbered `<table>_N` copy and
creates a fresh one on ClickHouse restart. The `clickstack` image is
pinned and excluded from Watchtower, so only a manual version bump orphans another `_N`
copy with no TTL of its own — these accumulate forever until dropped by
hand. First cleanup (2026-09-08) reclaimed ~47 GB this way.

ClickStack is pinned at `2.49.0`. The 2.45.0 bump (2026-11-17; bundled ClickHouse 26.10, 2.43.1 shipped 26.8) renamed every TTL'd log table aside (`trace_log_5`,
`part_log_1`, `metric_log_4`, …; `metric_log` switched to the bucketed schema) and the
renamed copies kept the old 7-day TTL. All `_N` tables were dropped after the upgrade.
Each bump is followed by the check below.

Measured 2026-12-15, before `query_views_log` and `opentelemetry_span_log` joined the file:
`opentelemetry_span_log` 381.9 MiB (19.06 M rows since 2026-11-18, bursty: 0.9 thousand to
5.6 million rows a day, up to 117 MiB on a busy day), `query_views_log` 291.0 MiB (3.84 M rows
since 2026-11-17, about 10 MiB a day) and an orphan `opentelemetry_span_log_0` 18.3 MiB
(2026-08-27 to 2026-09-29), together 691 MiB without any TTL.

Check for orphans and confirm the live table is the one being written:

```bash
docker exec clickstack clickhouse-client --query "
  SELECT table, formatReadableSize(sum(bytes_on_disk)) size, max(modification_time) newest
  FROM system.parts WHERE active AND database = 'system' AND table LIKE '%\_%'
  GROUP BY table ORDER BY sum(bytes_on_disk) DESC FORMAT PrettyCompact"
```

A stale `newest` (weeks/months old) confirms an orphan — drop it with
`DROP TABLE system.<table> SYNC`. Never drop the un-suffixed table itself.

## Dashboard read access — ClickHouse over the tailnet

Argo (on the Mac mini) renders its dashboards from ClickHouse directly, not from HyperDX.

| | |
|-|-|
| Endpoint | `http://<VPS_TAILSCALE_IP>:8123` (ClickHouse HTTP, no TLS; WireGuard encrypts the tailnet hop) |
| User | `argo_ro` |
| Password | `op://vps/clickstack/ARGO_RO_PASSWORD` (what the Argo side requests) |
| Hash ClickHouse checks | `op://vps/clickstack/ARGO_RO_PASSWORD_SHA256` (`.env.tpl` → `ARGO_RO_PASSWORD_SHA256` → `from_env` in `clickstack/argo-ro-user.xml`) |
| Scope | `SELECT` on `default.*` (`otel_*`, `hyperdx_*`); `system.*` is not granted |
| Limits | `readonly=1`, `max_execution_time` 15 s, `max_result_rows` 1,000,000, `max_memory_usage` 1 GB; all `throw`, so a query over a limit is cancelled |
| Source | `100.64.0.0/10` (the tailnet) |

Example (metrics are the 400-day table; always filter on `TimeUnix`, the sort key):

```bash
curl -sS --user "argo_ro:$ARGO_RO_PASSWORD" "http://<VPS_TAILSCALE_IP>:8123/" --data-binary "
  SELECT toStartOfHour(TimeUnix) AS t, MetricName, avg(Value) AS v
  FROM default.otel_metrics_gauge
  WHERE TimeUnix >= now() - INTERVAL 24 HOUR
  GROUP BY t, MetricName ORDER BY t FORMAT JSONEachRow"
```

**Reachability.** The tailnet ACL (`dotfiles-private/tailscale-acl.jsonc`) must grant the mini (`tag:devhost`) `tcp:8123` on `tag:vps`; without the grant the connection times out while ping works, as it does for any port not granted.

**Why the bind address matters.** Docker publishes ports through its own iptables rules, which bypass ufw: a
bare `8123:8123` would be open on the public address regardless of ufw's default-deny. The compose binding is
`${VPS_TAILSCALE_IP}:8123:8123`, the same as the 13133 health port, and 8123 is never routed through Traefik or the
Cloudflare tunnel. `lint-compose.py` rejects a port without that bind.

**Client notes.** `readonly=1` forbids changing any setting, so a client must not send settings (`SET`, or
URL parameters such as `max_execution_time`, `wait_end_of_query`): they fail with "Cannot modify ... in readonly mode".
The limits above are the user's profile and apply as-is.

**Other ClickHouse users.** The image ships `api` (password `api`) and `worker` (password `worker`) with full rights
and `::/0` as source. Nothing uses them (the query log shows `default` only), so `clickstack/argo-ro-user.xml` narrows both to loopback:
without that, publishing 8123 would expose them to every tailnet device. `default` (HyperDX's user) is untouched and
loopback-only already.

### Rotation / first setup

The VPS service account cannot write to 1Password, so both fields are written together from a machine with a
signed-in `op` (a different password and its hash must never be set apart):

```bash
p=$(openssl rand -base64 32 | tr -d '/+=\n')
h=$(printf %s "$p" | shasum -a 256 | cut -d' ' -f1)
op item edit clickstack --vault vps --account tkrumm "ARGO_RO_PASSWORD[password]=$p" "ARGO_RO_PASSWORD_SHA256[password]=$h"
```

Then `make clickstack-recreate` on the VPS (the config is bind-mounted, a plain `up -d` keeps the old one) and refresh the
Argo side's cached secret. Create the fields before pulling an `.env.tpl` that references them: one unresolvable
reference breaks every make target.

## Deploy regression to know about

**The `make <app>-up` targets pin the running image.** `${IMAGE_TAG:-...:latest}`
falls back to `:latest`, and RollHook never updates `:latest` (it tags by git SHA
only). A naive `up -d` would roll the running containers back to whatever was at
`:latest` when the registry was first seeded. So each RollHook app's `-up` target
reads the *currently running* image SHA out of docker and pins it, which makes
recreate-with-config-change work without pulling.

To deploy new code, always go through RollHook: push to the app's master (or use
the dev-only `make <app>-redeploy` where one exists). RollHook builds the
SHA-tagged image, pushes, and rolling-restarts the containers.

## RollHook deploy telemetry

Each deploy is one trace: the request that created the job (`POST /deploy`, or the manifest PUT that carries the image) holds `load image` and the job span `deploy <app>`, whose steps are `discover`, `validate`, `image`, `rollout` (`scale up`, `wait healthy`, `drain`) and `prune`. The per-job `Deploy:` log record sits inside that span. Dashboard `RollHook` (`observability/dashboards/rollhook.json`). Alert `rollhook silent < 1 sample (15m)` watches the `rollhook.queue.depth` gauge, which exports once a minute while RollHook runs. `rollhook error logs >= 1 (15m)` counts only failed deploy records (`deploy.status = failed`), grouped by `deploy.service` and `deploy.failure.kind` (tile `rollhook error logs (count)` on `Apps — Errors`, a line tile): each app and failure kind fires as its own alert, its group in the body as `Group: "<expression>:<app> <kind>"` and in the subject as `<name> [<app> <kind>]`. The other error lines (daemon unreachable, a failed image load) are not paged.

## References

- [Traefik OTLP tracing config (3.x)](https://doc.traefik.io/traefik/observability/tracing/opentelemetry/)
- [Traefik OTLP metrics config (3.x)](https://doc.traefik.io/traefik/observability/metrics/opentelemetry/)
- [Traefik helm-chart #1361 — env-var header bug](https://github.com/traefik/traefik-helm-chart/issues/1361)
- [Traefik #11992 — v3.5 OTLP regression](https://github.com/traefik/traefik/issues/11992)
- [ClickStack collector customization](https://clickhouse.com/docs/use-cases/observability/clickstack/ingesting-data/otel-collector)
- [OTel collector otlpreceiver — multi-instance + auth](https://github.com/open-telemetry/opentelemetry-collector/blob/main/receiver/otlpreceiver/README.md)
