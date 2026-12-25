#!/usr/bin/env python3
"""Telemetry lint: observability/services.yaml (the registry) against what prod ClickHouse received.

Contract: docs/observability.md -> "Telemetry lint". Read-only: every ClickHouse query carries a
time filter on the table's partition column and a LIMIT, and runs through `ssh vps docker exec
clickstack clickhouse-client` (Tailscale SSH, keyless: no 1Password prompt on the mini). The
seq-scan query reads pg_stat_user_tables of both Postgres servers in a read-only session (the VPS
container through the same ssh, the mini's server over its socket, so the lint runs on the mini).
The drift rule reads the HyperDX REST API with the agent access key from `secrets-run` (the offline
cache).

Output: one factory finding line per finding (`FACTORY-FINDING {json}`: key, owning repo, figure,
fixed value, evidence; software-factory docs/hygiene.md), then a summary table.
Exit 0: no findings. Exit 1: findings. Exit 2: the lint could not read prod (a probe error, not a
verdict; no finding line is printed). `--probe` exits 0 on findings, as the factory reads finding
lines only from a probe that succeeded.

A rule is silenced for one service in the registry (`ignore: {<rule>: <reason>}`), never here; so is the
error-class tolerance for a named external upstream's 5xx (`upstreams: {<server.address>: ...}`).
"""

import argparse
import datetime
import glob
import hashlib
import json
import math
import os
import re
import shlex
import subprocess
import sys

import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REGISTRY = os.path.join(ROOT, "observability", "services.yaml")

ENVIRONMENTS = {"prod", "dev"}
BAD_VERSIONS = {"local", "dev", "unknown", "latest", "0.0.0"}
CONTAINER_ID = re.compile(r"^[0-9a-f]{12,64}$")
SIGNALS = ("traces", "logs", "metrics")
# The 1 % bound of the empty-Body rule and the silence window.
EMPTY_BODY_SHARE = 0.01
SILENCE_HOURS = 24
# The share of a browser service's rows that may lack an environment or a version: a bundle cached before a fix stays reachable.
CLIENT_STALE_SHARE = 0.01
# The alert-error window; HyperDX keeps the history for 30 days.
ALERT_ERROR_DAYS = 7
ALERT_ERROR_LIMIT = 500

# --- the factory's finding line (software-factory docs/hygiene.md, "A probe that finds many things")
FINDING_PREFIX = "FACTORY-FINDING "
KEY_LENGTH = 64
EVIDENCE_LENGTH = 240

# --- ceilings of the standing queries and the standard rules (docs/observability.md -> "Standing queries")
UPTIME_MINUTES = 10
DEPLOY_MINUTES = 30
ROUTE_SHARE = 0.5
ROUTE_MIN_SPANS = 100  # server spans in 24 h below which a share says nothing
SCANS_PER_DAY = 100
SCAN_MIN_ROWS = 1000  # smaller tables are cheapest read in full, whatever the count
SCAN_MIN_READ = 500  # rows an average sequential scan must read to count as a full one


def owned_elsewhere_tags():
    """Tags of dashboards and alerts another repo owns: read from hyperdx-sync.sh, the one place that lists them."""
    with open(os.path.join(ROOT, "scripts", "hyperdx-sync.sh")) as f:
        match = re.search(r'^OWNED_ELSEWHERE_TAGS="([^"]*)"', f.read(), re.M)
    if not match:
        raise SystemExit("telemetry-lint: OWNED_ELSEWHERE_TAGS not found in scripts/hyperdx-sync.sh")
    return set(match.group(1).split())


RULES = (
    "unregistered",  # a service.name that emits but is not in the registry
    "silent",  # an expected signal with no rows for more than SILENCE_HOURS
    "environment",  # deployment.environment.name missing, not prod/dev, or not the registry's env
    "namespace",  # service.namespace missing
    "version",  # service.version missing or local/unknown/latest/0.0.0 on a prod service
    "host",  # host.name missing or shaped like a container ID
    "body-empty",  # empty log Body above EMPTY_BODY_SHARE
    "untraced-logs",  # logs without TraceId above budget.untraced_logs
    "volume",  # rows per day above budget.<signal>
    "standard-names",  # marked `standard: basalt-server`, without a standard request span or the uptime gauge
    "drift",  # alert or dashboard on one side of prod / observability/ only
    "route-name",  # a standard server's span name that is not `{METHOD} {route template}`
    "uptime",  # a standard server without an uptime gauge sample in UPTIME_MINUTES
    "error-class",  # error spans outside the minutes after a deploy
    "seq-scan",  # a Postgres table read in full more than SCANS_PER_DAY
    "route-share",  # one route above ROUTE_SHARE of a service's server spans
    "alert-error",  # an alert whose delivery or query failed in the last ALERT_ERROR_DAYS
)


class ProbeError(Exception):
    """The lint could not read prod."""


# --------------------------------------------------------------------------- registry


def load_registry(path):
    with open(path) as f:
        doc = yaml.safe_load(f)
    return {entry["name"]: entry for entry in doc.get("services", [])}


def load_postgres(path):
    """The registry's `postgres` section: schema owners the services do not name, and silenced tables."""
    with open(path) as f:
        return yaml.safe_load(f).get("postgres") or {}


def standard_services(registry):
    return sorted(n for n, e in registry.items() if e.get("standard") == STANDARD and e.get("status") != "retired")


def expected_signals(entry):
    """The signals whose silence is a finding: all of `signals`, a subset, or none."""
    declared = entry.get("expected", "all")
    if declared == "none" or declared is None:
        return []
    if declared == "all":
        return [s for s in entry.get("signals", []) if s in SIGNALS]
    return [s for s in declared if s in SIGNALS]


# --------------------------------------------------------------------------- collection

LOGS = ("otel_logs", "logs", "TimestampTime")
TRACES = ("otel_traces", "traces", "Timestamp")
METRIC_TABLES = tuple(
    ("otel_metrics_" + kind, "metrics", "TimeUnix")
    for kind in ("gauge", "sum", "histogram", "exponential_histogram", "summary")
)
ALL_TABLES = (TRACES, LOGS) + METRIC_TABLES
# Session replay only feeds the "unregistered" rule: the registry lists no signal for it.
SESSIONS = ("hyperdx_sessions", "sessions", "TimestampTime")


# Row limits of the queries; they ask for one more, so a truncated result is an error, not a quiet gap.
LIMITS = {"activity": 2000, "attrs": 20000, "logs": 2000, "standard": 2000, "errors": 2000, "routes": 2000,
          "uptime": 2000, "upstreams": 200, "names": 40000}  # names: NAMES_PER_SERVICE rows for up to 200 standard services
# Span names per service the route-name query returns, most frequent first: a service with raw paths has
# thousands, and its count is then a lower bound rather than a failed run.
NAMES_PER_SERVICE = 200

# What a `standard: basalt-server` service emits: server spans named `{METHOD} {route template}` with the two
# attributes of that name, and the uptime gauge. standard-names asks for at least one such span
# (STANDARD_SPAN); route-name judges the name of each server span, and a conforming one passes (bad_span_name).
STANDARD = "basalt-server"
UPTIME_METRIC = "process.uptime"
STANDARD_SPAN = (
    "SpanKind = 'Server' AND SpanAttributes['http.route'] != '' AND SpanName = "
    "concat(SpanAttributes['http.request.method'], ' ', SpanAttributes['http.route'])"
)


HTTP_STATUS_SQL = (
    "if(SpanAttributes['http.response.status_code'] != '', SpanAttributes['http.response.status_code'], "
    "SpanAttributes['http.status_code'])"
)


def union(selects):
    return " UNION ALL ".join(selects)


def quoted(values):
    return ", ".join("'" + v.replace("\\", "\\\\").replace("'", "\\'") + "'" for v in values)


# The three standing and two standard-name queries. A span's error class is its exception type, else
# its HTTP status, gRPC status or error.type; one span name of the class is carried as an example. A client
# span also carries its server.address and HTTP status, which the registry's `upstreams` are matched on.
ERRORS_SQL = (
    "SELECT 'errors' AS q, service, class, address, status, any(name) AS name, count() AS rows FROM ("
    "SELECT e.service AS service, e.name AS name, e.address AS address, "
    "if(e.address != '', e.http, '') AS status, multiIf(e.exception != '', e.exception, "
    "e.http != '', concat('HTTP ', e.http), e.grpc != '', concat('gRPC ', e.grpc), "
    "e.error_type != '', e.error_type, 'unclassified') AS class FROM ("
    "SELECT ServiceName AS service, SpanName AS name, Timestamp AS at, "
    "if(SpanKind = 'Client', SpanAttributes['server.address'], '') AS address, "
    "Events.Attributes[indexOf(Events.Name, 'exception')]['exception.type'] AS exception, "
    "SpanAttributes['error.type'] AS error_type, "
    f"{HTTP_STATUS_SQL} AS http, SpanAttributes['rpc.grpc.status_code'] AS grpc "
    "FROM otel_traces WHERE Timestamp > now() - INTERVAL 1 DAY AND StatusCode = 'Error') AS e "
    "LEFT JOIN (SELECT service, groupArray(first) AS deploys FROM ("
    "SELECT ServiceName AS service, min(Timestamp) AS first FROM otel_traces "
    "WHERE Timestamp > now() - INTERVAL 7 DAY GROUP BY service, ResourceAttributes['service.version']) "
    "GROUP BY service) AS d ON e.service = d.service "
    f"WHERE NOT arrayExists(first -> e.at >= first AND e.at < first + INTERVAL {DEPLOY_MINUTES} MINUTE, d.deploys)"
    ") GROUP BY service, class, address, status ORDER BY rows DESC, service, class, address, status"
)
METHOD_SQL = "if(SpanAttributes['http.request.method'] != '', SpanAttributes['http.request.method'], SpanAttributes['http.method'])"
ROUTES_SQL = (
    "SELECT 'routes' AS q, service, sum(spans) AS total, argMax(route, spans) AS route, max(spans) AS rows FROM ("
    "SELECT ServiceName AS service, if(SpanAttributes['http.route'] != '', "
    f"trimBoth(concat({METHOD_SQL}, ' ', SpanAttributes['http.route'])), SpanName) AS route, count() AS spans "
    "FROM otel_traces WHERE Timestamp > now() - INTERVAL 1 DAY AND SpanKind = 'Server' GROUP BY service, route"
    ") GROUP BY service ORDER BY service"
)


def standard_queries(services):
    where = f"ServiceName IN ({quoted(services)})"
    names = (
        f"SELECT 'names' AS q, ServiceName AS service, SpanName AS name, SpanAttributes['http.route'] AS route, "
        f"{METHOD_SQL} AS method, SpanAttributes['http.response.status_code'] AS status, count() AS rows "
        f"FROM otel_traces WHERE Timestamp > now() - INTERVAL 1 DAY AND SpanKind = 'Server' AND {where} "
        f"GROUP BY service, name, route, method, status ORDER BY rows DESC LIMIT {NAMES_PER_SERVICE} BY service "
        f"LIMIT {LIMITS['names'] + 1}"
    )
    uptime = (
        "SELECT 'uptime' AS q, ServiceName AS service, count() AS rows FROM otel_metrics_gauge "
        f"WHERE TimeUnix > now() - INTERVAL {UPTIME_MINUTES} MINUTE AND MetricName = '{UPTIME_METRIC}' AND {where} "
        f"GROUP BY service LIMIT {LIMITS['uptime'] + 1}"
    )
    return [names, uptime]


def named_upstreams(registry):
    """(service, server.address) of every upstream a live registry entry names."""
    return sorted((name, address) for name, entry in registry.items() if entry.get("status") != "retired"
                  for address in entry.get("upstreams") or {})


def upstream_query(upstreams):
    """All client spans to each named upstream and how many of them answered 5xx: the share error-class tolerates."""
    pairs = ", ".join(f"({quoted(pair)})" for pair in upstreams)
    return (
        "SELECT 'upstreams' AS q, ServiceName AS service, SpanAttributes['server.address'] AS address, "
        f"count() AS total, countIf(startsWith({HTTP_STATUS_SQL}, '5')) AS rows FROM otel_traces "
        "WHERE Timestamp > now() - INTERVAL 1 DAY AND SpanKind = 'Client' "
        f"AND (ServiceName, SpanAttributes['server.address']) IN ({pairs}) "
        f"GROUP BY service, address LIMIT {LIMITS['upstreams'] + 1}"
    )


def build_queries(standard=(), upstreams=()):
    """The read-only queries; every row is tagged with its query name in column q. The two standard-name
    queries run only when the registry marks a service as standard, the upstream one only when it names one."""
    activity = union(
        f"SELECT '{sig}' AS signal, ServiceName AS service, count() AS rows7d, "
        f"countIf({col} > now() - INTERVAL 1 DAY) AS rows24h, toUnixTimestamp(max({col})) AS last "
        f"FROM {table} WHERE {col} > now() - INTERVAL 7 DAY GROUP BY signal, service"
        for table, sig, col in ALL_TABLES + (SESSIONS,)
    )
    attrs = union(
        f"SELECT '{sig}' AS signal, ServiceName AS service, "
        f"ResourceAttributes['deployment.environment.name'] AS env, "
        f"ResourceAttributes['service.namespace'] AS ns, "
        f"ResourceAttributes['service.version'] AS version, "
        f"ResourceAttributes['host.name'] AS host, count() AS rows "
        f"FROM {table} WHERE {col} > now() - INTERVAL 1 DAY GROUP BY signal, service, env, ns, version, host"
        for table, sig, col in ALL_TABLES
    )
    standard_names = union([
        f"SELECT ServiceName AS service, countIf(SpanKind = 'Server') AS server_spans, "
        f"countIf({STANDARD_SPAN}) AS routed, 0 AS uptime FROM otel_traces "
        "WHERE Timestamp > now() - INTERVAL 1 DAY GROUP BY service",
        "SELECT ServiceName AS service, 0 AS server_spans, 0 AS routed, count() AS uptime FROM otel_metrics_gauge "
        f"WHERE TimeUnix > now() - INTERVAL 1 DAY AND MetricName = '{UPTIME_METRIC}' GROUP BY service",
    ])
    return [
        "SELECT 'activity' AS q, signal, service, sum(rows7d) AS rows7d, sum(rows24h) AS rows24h, "
        f"max(last) AS last FROM ({activity}) GROUP BY signal, service ORDER BY service, signal LIMIT {LIMITS['activity'] + 1}",
        "SELECT 'attrs' AS q, signal, service, env, ns, version, host, sum(rows) AS rows "
        f"FROM ({attrs}) GROUP BY signal, service, env, ns, version, host ORDER BY service, signal LIMIT {LIMITS['attrs'] + 1}",
        "SELECT 'logs' AS q, ServiceName AS service, count() AS total, countIf(Body = '') AS empty_body, "
        "countIf(TraceId = '') AS untraced FROM otel_logs WHERE TimestampTime > now() - INTERVAL 1 DAY "
        f"GROUP BY service ORDER BY service LIMIT {LIMITS['logs'] + 1}",
        "SELECT 'standard' AS q, service, sum(server_spans) AS server_spans, sum(routed) AS routed, sum(uptime) AS uptime "
        f"FROM ({standard_names}) GROUP BY service ORDER BY service LIMIT {LIMITS['standard'] + 1}",
        f"{ERRORS_SQL} LIMIT {LIMITS['errors'] + 1}",
        f"{ROUTES_SQL} LIMIT {LIMITS['routes'] + 1}",
    ] + (standard_queries(standard) if standard else []) + ([upstream_query(upstreams)] if upstreams else [])


def clickhouse(ssh, standard=(), upstreams=()):
    """Run the queries on the prod ClickStack; returns {query name: [row dict]}."""
    script = "\n".join(sql + ";" for sql in build_queries(standard, upstreams))
    remote = "docker exec -i clickstack clickhouse-client --multiquery --format JSONEachRow"
    try:
        proc = subprocess.run(shlex.split(ssh) + [remote], input=script, capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise ProbeError(f"ClickHouse unreachable ({ssh}): {exc}") from exc
    if proc.returncode != 0:
        raise ProbeError(f"ClickHouse query failed (exit {proc.returncode}): {proc.stderr.strip()[:300]}")
    try:
        snap = parse_rows(proc.stdout)
    except (ValueError, KeyError, TypeError) as exc:
        raise ProbeError(f"ClickHouse answered something unparseable: {exc}") from exc
    for name, rows in snap.items():
        if len(rows) > LIMITS[name]:
            raise ProbeError(f"query {name} hit its limit of {LIMITS[name]} rows: raise LIMITS in scripts/telemetry-lint.py")
    return snap


COUNTS = ("rows7d", "rows24h", "last", "rows", "total", "empty_body", "untraced", "server_spans", "routed", "uptime")


def parse_rows(text):
    """JSONEachRow lines to {query name: [row]}; ClickHouse may quote 64-bit counts, so they are made ints."""
    out = {name: [] for name in LIMITS}
    for line in text.splitlines():
        if line.strip():
            row = json.loads(line)
            for key in COUNTS:
                if key in row:
                    row[key] = int(row[key])
            out[row.pop("q")].append(row)
    return out


# Read from the history, not from the alert's executionErrors: every evaluation overwrites that field, so it is
# empty again once the alert is OK. Error types and counts only: a message can name a host.
ALERT_ERRORS_JS = (
    "print(JSON.stringify(db.alerthistories.aggregate(["
    "{$match: {state: 'ERROR', createdAt: {$gte: new Date(Date.now() - " + str(ALERT_ERROR_DAYS * 86400000) + ")}}},"
    "{$unwind: '$errors'},"
    "{$group: {_id: {alert: '$alert', type: '$errors.type'}, count: {$sum: 1}}},"
    "{$limit: " + str(ALERT_ERROR_LIMIT + 1) + "}"
    "]).toArray().map(function (r) {"
    "var a = db.alerts.findOne({_id: r._id.alert}, {name: 1});"
    "return {alert: a ? a.name || String(r._id.alert) : null, type: r._id.type, count: r.count};"
    "})))"
)


def alert_errors(ssh):
    """[{alert, type, count}] of the failed evaluations in HyperDX's store, read through the same ssh door."""
    remote = f"docker exec clickstack mongo --quiet hyperdx --eval {shlex.quote(ALERT_ERRORS_JS)}"
    try:
        proc = subprocess.run(shlex.split(ssh) + [remote], capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise ProbeError(f"HyperDX store unreachable ({ssh}): {type(exc).__name__}") from exc
    if proc.returncode != 0:
        raise ProbeError(f"HyperDX store query failed (exit {proc.returncode})")
    try:
        rows = json.loads(proc.stdout.strip().splitlines()[-1])
        rows = [{"alert": r["alert"], "type": str(r["type"]), "count": int(r["count"])} for r in rows]
    except (IndexError, ValueError, KeyError, TypeError) as exc:
        raise ProbeError("HyperDX store answered something unparseable") from exc
    if len(rows) > ALERT_ERROR_LIMIT:
        raise ProbeError(f"alert history query hit its limit of {ALERT_ERROR_LIMIT} rows: raise ALERT_ERROR_LIMIT")
    return rows


TABLE_LIMIT = 200  # per database; the query asks for one more, so a truncated read is an error
# Cumulative counters since the server's statistics were last reset, of tables scanned in the last day.
# No row of any table is read: pg_stat_user_tables holds counts and names only.
TABLES_SQL = (
    "SELECT json_build_object('schema', schemaname, 'table', relname, 'scans', seq_scan, "
    "'read', seq_tup_read, 'rows', n_live_tup, 'days', extract(epoch FROM now() - coalesce("
    "(SELECT stats_reset FROM pg_stat_database WHERE datname = current_database()), "
    "(SELECT stats_reset FROM pg_stat_bgwriter), pg_postmaster_start_time())) / 86400) "
    "FROM pg_stat_user_tables WHERE last_seq_scan > now() - INTERVAL '1 day' "
    f"AND n_live_tup >= {SCAN_MIN_ROWS} ORDER BY seq_scan DESC LIMIT {TABLE_LIMIT + 1};"
)
DATABASES_SQL = "SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate ORDER BY 1 LIMIT 100;"
READ_ONLY = "PGOPTIONS='-c default_transaction_read_only=on -c statement_timeout=30000'"


def psql(command, sql, what):
    try:
        proc = subprocess.run(command, input=sql, capture_output=True, text=True, timeout=45)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise ProbeError(f"Postgres unreachable ({what}): {type(exc).__name__}") from exc
    if proc.returncode != 0:
        # psql names databases and roles in its errors; the VPS's are not for this output.
        detail = proc.stderr.strip()[:200] if what.startswith("mini") else "see make shell-postgres on the server"
        raise ProbeError(f"Postgres query failed ({what}, exit {proc.returncode}): {detail}")
    return [line for line in proc.stdout.splitlines() if line.strip()]


def table_rows(lines, server, database):
    if len(lines) > TABLE_LIMIT:
        raise ProbeError(f"table query hit its limit of {TABLE_LIMIT} rows ({server}): raise TABLE_LIMIT")
    try:
        return [dict(json.loads(line), server=server, database=database) for line in lines]
    except (ValueError, TypeError) as exc:
        raise ProbeError(f"Postgres answered something unparseable ({server})") from exc


def postgres_tables(ssh, local):
    """pg_stat_user_tables of the VPS container (its one apps database) and of every mini database."""
    # The database name and user stay inside the container: both are secrets of this public repo.
    inside = f'{READ_ONLY} psql -X -At -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -f -'
    vps = shlex.split(ssh) + [f"docker exec -i postgres sh -c {shlex.quote(inside)}"]
    rows = table_rows(psql(vps, TABLES_SQL, "vps"), "vps", "")
    base = ["env", *shlex.split(READ_ONLY), *shlex.split(local), "-X", "-At", "-v", "ON_ERROR_STOP=1"]
    for database in psql(base + ["-d", "postgres"], DATABASES_SQL, "mini"):
        if "_test" in database:  # scratch databases a test run creates and drops
            continue
        rows += table_rows(psql(base + ["-d", database], TABLES_SQL, f"mini {database}"), "mini", database)
    return rows


def scan_rates(rows, state_path, now):
    """Adds `per_day` and `window` to each table row: the rate since this host's newest reading that is at
    least a day old, so a fixed table drops out within two weekly runs. Without one (the first runs, or a
    statistics reset) the average since the reset. Readings live in one JSON file; losing it is harmless."""
    try:
        with open(state_path) as f:
            state = json.load(f)
    except (OSError, ValueError):
        state = {}
    for row in rows:
        key = f"{row['server']}:{row['database']}:{row['schema']}.{row['table']}"
        # a reading from before the statistics were reset counts something else
        reset = now - float(row["days"]) * 86400
        readings = [r for r in state.get(key, []) if r[0] >= reset]
        if readings and row["scans"] < readings[-1][1]:
            readings = []
        old = [r for r in readings if now - r[0] >= 86400]
        if old:
            at, scans = old[-1]
            days = (now - at) / 86400
            row["per_day"], row["window"] = (row["scans"] - scans) / days, f"over the last {days:.0f} d"
            readings = readings[readings.index(old[-1]):]
        else:
            row["per_day"] = row["scans"] / max(1.0, float(row["days"]))
            row["window"] = "average since the statistics reset"
        if not readings or now - readings[-1][0] >= 3600:
            readings = readings + [[now, row["scans"]]]
        state[key] = readings
    try:
        os.makedirs(os.path.dirname(state_path) or ".", exist_ok=True)
        with open(state_path + ".tmp", "w") as f:
            json.dump(state, f)
        os.replace(state_path + ".tmp", state_path)
    except OSError as exc:
        print(f"telemetry-lint: scan readings not saved: {exc}", file=sys.stderr)


def command_failure(exc):
    """Why a command failed, without the exception's text: that one quotes the whole command."""
    if isinstance(exc, subprocess.CalledProcessError):
        return f"exit {exc.returncode}: {(exc.stderr or '').strip()}"
    if isinstance(exc, subprocess.TimeoutExpired):
        return f"timed out after {exc.timeout} s"
    if isinstance(exc, OSError):
        return exc.strerror or type(exc).__name__
    return f"unexpected answer ({type(exc).__name__})"


def hyperdx_names():
    """(dashboard names, alert names) in prod, minus those another repo owns."""
    key = os.environ.get("HYPERDX_PROD_ACCESS_KEY")
    base = os.environ.get("HYPERDX_PROD_BASE_URL")
    try:
        if not key:
            key = subprocess.run(
                ["secrets-run", "read", "op://vps/clickstack/AGENT_ACCESS_KEY"],
                capture_output=True, text=True, timeout=20, check=True,
            ).stdout.strip()
        if not base:
            domain = subprocess.run(
                ["secrets-run", "read", "op://vps/config/DOMAIN"],
                capture_output=True, text=True, timeout=20, check=True,
            ).stdout.strip()
            base = f"https://hyperdx.{domain}"
    except (OSError, subprocess.SubprocessError) as exc:
        raise ProbeError(f"HyperDX key unavailable (set HYPERDX_PROD_ACCESS_KEY, or run where secrets-run exists): {command_failure(exc)}") from exc
    owned = owned_elsewhere_tags()
    names = []
    for path in ("dashboards", "alerts"):
        try:
            proc = subprocess.run(
                ["curl", "-fsS", "--max-time", "30", f"{base}/api/api/v2/{path}", "-H", "@-"],
                input=f"Authorization: Bearer {key}\n", capture_output=True, text=True, timeout=45, check=True,
            )
            data = json.loads(proc.stdout)["data"]
        except (OSError, subprocess.SubprocessError, ValueError, KeyError) as exc:
            raise ProbeError(f"HyperDX /{path} unreadable: {command_failure(exc)}") from exc
        names.append({d["name"] for d in data if not owned & set(d.get("tags") or [])})
    return names[0], names[1]


def exported_names():
    """(dashboard names, alert names) in observability/dashboards and observability/alerts."""
    result = []
    for kind in ("dashboards", "alerts"):
        names = set()
        for path in sorted(glob.glob(os.path.join(ROOT, "observability", kind, "*.json"))):
            with open(path) as f:
                names.add(json.load(f)["name"])
        result.append(names)
    return result[0], result[1]


# --------------------------------------------------------------------------- rules


def slug(text):
    """A key part of the finding line; a part that had to be rewritten keeps a hash, so two names stay two keys."""
    clean = re.sub(r"[^a-z0-9._-]+", "-", text.lower()).strip("-.")
    if clean == text:
        return clean
    return f"{clean}-{hashlib.sha1(text.encode()).hexdigest()[:6]}"


def finding_key(*parts):
    key = ".".join(slug(p) for p in parts if p)
    if len(key) <= KEY_LENGTH:
        return key
    return f"{key[:KEY_LENGTH - 9]}-{hashlib.sha1(key.encode()).hexdigest()[:8]}"


class Finding:
    """One finding: `value` is what was measured, and `value <op> fixed` is false until it is fixed."""

    def __init__(self, rule, service, measured, repo, value, unit, fixed, op="<=", subject=""):
        self.rule, self.service, self.measured, self.repo = rule, service, measured, repo
        # rounded up to three decimals: readable, and never rounded down onto a fixed value it is above
        self.value = math.ceil(value * 1000) / 1000 if isinstance(value, float) else value
        self.unit, self.fixed, self.op = unit, fixed, op
        self.key = finding_key(rule, service, subject)

    def line(self):
        body = {
            "key": self.key,
            "repo": self.repo,
            "figure": {"value": self.value, "unit": self.unit},
            "fixed": {"op": self.op, "value": self.fixed},
            "evidence": " ".join(f"{self.rule} {self.service}: {self.measured}".split())[:EVIDENCE_LENGTH],
        }
        return FINDING_PREFIX + json.dumps(body, ensure_ascii=False)


# A path segment that is a value, not part of a template: a number, a UUID, a long hex string or token.
RAW_SEGMENT = re.compile(
    r"^(\d+|[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}|[0-9a-fA-F]{12,}"
    r"|(?=[^/]*\d)(?=[^/]*[A-Za-z])[A-Za-z0-9_~=-]{20,}|[^/]*@[^/]*)$"
)
METHODS = "GET|HEAD|POST|PUT|PATCH|DELETE|OPTIONS|CONNECT|TRACE"


def mask(name):
    """A span name or route with its values replaced, safe to print: raw paths can carry tokens."""
    path = name.split("?", 1)[0].split("#", 1)[0]
    return "/".join("{value}" if RAW_SEGMENT.match(part) else part for part in path.split("/"))[:80]


def bad_span_name(row):
    """Why a server span name is not `{METHOD} {route template}`, or None."""
    name, route = row["name"], row["route"]
    parts = name.split(" ", 1)
    if re.fullmatch(METHODS, name):
        # semantic conventions: a request no route matched is named by its method alone
        return None if not route and row["status"] in ("404", "405") else "method without a route"
    if len(parts) != 2 or not re.fullmatch(METHODS, parts[0]) or not parts[1].startswith("/"):
        return "not {METHOD} {route template}"
    if "?" in parts[1] or any(RAW_SEGMENT.match(s) for s in parts[1].split("/")):
        return "raw path"
    if route and parts[1] != route:
        return "differs from http.route"
    return None


def postgres_owner(registry, owners, database, schema):
    """(owning repo, registry entries of that product) of a table. The database names the owner where an app
    has its own, else the schema: the registry's `postgres.owners`, then a service of that repo, product or
    name prefix. No match is this repo."""
    for name in (database, schema):
        if name in ("", "postgres", "shared", "public"):
            continue
        part = name.replace("_", "-")
        entries = [e for n, e in registry.items()
                   if part in (e.get("repo"), e.get("namespace"), n) or n.startswith(part + "-")]
        if name in owners:
            return owners[name], entries
        repos = {e.get("repo") for e in entries}
        if len(repos) == 1:
            return repos.pop() or "vps", entries
    return "vps", []


def pct(part, whole):
    return f"{100 * part / whole:.1f} %" if whole else "0 %"


def fmt_age(now, last):
    hours = (now - last) / 3600
    return f"{hours:.0f} h" if hours < 72 else f"{hours / 24:.0f} d"


def top(counter, limit=3):
    """`'a' x 10, '' x 2` for the largest buckets of a {value: rows} map."""
    items = sorted(counter.items(), key=lambda kv: -kv[1])[:limit]
    return ", ".join(f"{v!r} x {n}" for v, n in items)


def tally(rows, key, wanted):
    """{value: rows} of the rows whose `key` value passes `wanted`."""
    out = {}
    for r in rows:
        if wanted(r[key]):
            out[r[key]] = out.get(r[key], 0) + r["rows"]
    return out


def stale_client_share(entry, bad, total):
    """A host: client service: an old browser bundle keeps the keys it was built without, so a trickle of such rows is no finding."""
    return entry.get("host") == "client" and bad <= CLIENT_STALE_SHARE * total


def evaluate(registry, snap, now, drift=None, postgres=None, skipped=None):
    """Findings for one snapshot. `now` is epoch seconds; `drift` is ((prod dashboards, alerts), (exported ...));
    `postgres` is the registry's section of that name. A finding `ignore` silences goes to `skipped` with its reason."""
    findings = []
    postgres = postgres or {}

    def skip(rule, service, reason):
        line = f"skipped {rule} {service}: {reason}"
        if skipped is not None and line not in skipped:
            skipped.append(line)

    def add(rule, service, measured, value, unit, fixed, op="<=", subject=""):
        entry = registry.get(service)
        if entry is not None and rule in (entry.get("ignore") or {}):
            skip(rule, service, entry["ignore"][rule])
            return
        repo = (entry or {}).get("repo") or "vps"
        findings.append(Finding(rule, service, measured, repo, value, unit, fixed, op, subject))

    def live(service):
        entry = registry.get(service)
        return entry if entry is not None and entry.get("status") != "retired" else None

    def retired(service):
        return (registry.get(service) or {}).get("status") == "retired"

    activity = {}
    for row in snap["activity"]:
        activity.setdefault(row["service"], {})[row["signal"]] = row

    for name in sorted(activity):
        if name not in registry:
            seen = ", ".join(f"{s} {r['rows7d']} rows/7d" for s, r in sorted(activity[name].items()))
            total = sum(r["rows7d"] for r in activity[name].values())
            add("unregistered", name, f"not in observability/services.yaml, emits {seen}", total, "rows/7d", 0)

    for name, entry in sorted(registry.items()):
        if not live(name):
            continue
        for sig in expected_signals(entry):
            row = activity.get(name, {}).get(sig)
            if row is None:
                add("silent", name, f"no {sig} in 7 d", 7 * 24, "h", SILENCE_HOURS, subject=sig)
            elif now - row["last"] > SILENCE_HOURS * 3600:
                add("silent", name, f"no {sig} for {fmt_age(now, row['last'])}",
                    (now - row["last"]) / 3600, "h", SILENCE_HOURS, subject=sig)

    by_service = {}
    for row in snap["attrs"]:
        by_service.setdefault(row["service"], []).append(row)
    for name, rows in sorted(by_service.items()):
        entry = live(name)
        if not entry:
            continue
        total = sum(r["rows"] for r in rows)
        want_env = entry.get("env", "prod")

        bad_env = tally(rows, "env", lambda e: e not in ENVIRONMENTS)
        wrong_env = tally(rows, "env", lambda e: e in ENVIRONMENTS and e != want_env)
        parts = []
        if bad_env:
            shown = {("<unset>" if e == "" else e): n for e, n in bad_env.items()}
            parts.append(f"{top(shown)} of {total} rows (24 h); want exactly prod or dev")
        if wrong_env:
            parts.append(f"{top(wrong_env)} of {total} rows (24 h); registry says {want_env}")
        bad_count = sum(bad_env.values()) + sum(wrong_env.values())
        if parts and not stale_client_share(entry, bad_count, total):
            add("environment", name, "; ".join(parts), bad_count, "rows/24h", 0)

        missing_ns = sum(tally(rows, "ns", lambda v: v == "").values())
        if missing_ns:
            add("namespace", name, f"{missing_ns} of {total} rows ({pct(missing_ns, total)}, 24 h) without service.namespace",
                missing_ns, "rows/24h", 0)

        if want_env == "prod":
            bad_ver = tally(rows, "version", lambda v: v == "" or v in BAD_VERSIONS)
            n = sum(bad_ver.values())
            if n and not stale_client_share(entry, n, total):
                shown = {("<unset>" if v == "" else v): c for v, c in bad_ver.items()}
                add("version", name, f"{top(shown)}: {n} of {total} rows ({pct(n, total)}, 24 h)", n, "rows/24h", 0)

        if entry.get("host") != "client":
            bad_host = tally(rows, "host", lambda h: h == "" or bool(CONTAINER_ID.match(h)))
            if bad_host:
                n = sum(bad_host.values())
                shown = {("<unset>" if h == "" else h): c for h, c in bad_host.items()}
                add("host", name, f"{top(shown)}: {n} of {total} rows ({pct(n, total)}, 24 h)", n, "rows/24h", 0)

    standard = {row["service"]: row for row in snap.get("standard", [])}
    for name, entry in sorted(registry.items()):
        if not live(name) or entry.get("standard") != STANDARD:
            continue
        row = standard.get(name, {})
        if not row.get("routed"):
            add("standard-names", name,
                f"no server span named '{{METHOD}} {{route}}' in 24 h ({row.get('server_spans', 0)} server spans)",
                0, "spans/24h", 1, op=">=", subject="spans")
        if not row.get("uptime"):
            add("standard-names", name, f"no {UPTIME_METRIC} gauge in 24 h", 0, "samples/24h", 1, op=">=",
                subject="gauge")

    for row in snap["logs"]:
        name, total = row["service"], row["total"]
        entry = live(name)
        if not entry or not total:
            continue
        if row["empty_body"] / total > EMPTY_BODY_SHARE:
            add("body-empty", name, f"{row['empty_body']} of {total} log records ({pct(row['empty_body'], total)}, 24 h) have an empty Body",
                100 * row["empty_body"] / total, "%", 100 * EMPTY_BODY_SHARE)
        limit = (entry.get("budget") or {}).get("untraced_logs")
        if limit is not None and row["untraced"] / total > limit:
            add("untraced-logs", name, f"{pct(row['untraced'], total)} of {total} logs (24 h) have no TraceId, ceiling {limit:.0%}",
                row["untraced"] / total, "share", limit)

    for name, sigs in sorted(activity.items()):
        entry = live(name)
        if not entry:
            continue
        for sig in SIGNALS:
            limit = (entry.get("budget") or {}).get(sig)
            row = sigs.get(sig)
            if limit is not None and row and row["rows24h"] > limit:
                add("volume", name, f"{row['rows24h']} {sig} rows in 24 h, ceiling {limit}/day",
                    row["rows24h"], "rows/24h", limit, subject=sig)

    if drift is not None:
        for i, kind in enumerate(("dashboard", "alert")):
            prod, repo = drift[0][i], drift[1][i]
            for n in sorted(prod - repo):
                add("drift", "observability", f"{kind} {n!r} is in prod, not in observability/ (make hyperdx-export ENV=prod)",
                    1, "objects", 0, subject=f"{kind} {n}")
            for n in sorted(repo - prod):
                add("drift", "observability", f"{kind} {n!r} is in observability/, not in prod (make hyperdx-apply ENV=prod)",
                    1, "objects", 0, subject=f"{kind} {n}")

    marked = standard_services(registry)
    bad_names = {}
    for row in snap.get("names", []):
        if row["service"] in marked and bad_span_name(row):
            bad_names.setdefault(row["service"], []).append(row)
    for name, rows in sorted(bad_names.items()):
        spans = sum(r["rows"] for r in rows)
        worst = max(rows, key=lambda r: r["rows"])
        add("route-name", name, f"{spans} server spans (24 h) in {len(rows)} badly named groups, e.g. "
            f"{mask(worst['name'])!r}: {bad_span_name(worst)}", spans, "spans/24h", 0)

    beating = {r["service"] for r in snap.get("uptime", []) if r["rows"]}
    for name in marked:
        if name not in beating:
            add("uptime", name, f"no {UPTIME_METRIC} sample in {UPTIME_MINUTES} min", 0, f"samples/{UPTIME_MINUTES}m", 1, op=">=")

    # A named upstream's own 5xx are left out while they are at most its share of the calls to it.
    tolerated = {}
    for row in snap.get("upstreams", []):
        spec = ((live(row["service"]) or {}).get("upstreams") or {}).get(row["address"])
        if spec and row["rows"] / row["total"] <= spec["max_error_share"]:
            tolerated[(row["service"], row["address"])] = (row, spec)

    errors, left_out = {}, {}
    for row in snap.get("errors", []):
        if retired(row["service"]):
            continue
        key = (row["service"], row.get("address", ""))
        if key in tolerated and row.get("status", "").startswith("5"):
            left_out[key] = left_out.get(key, 0) + row["rows"]
        else:
            errors.setdefault(row["service"], []).append(row)
    for (name, address), spans in sorted(left_out.items()):
        calls, spec = tolerated[(name, address)]
        skip("error-class", name,
             f"{spans} error spans left out: {calls['rows']} of {calls['total']} client spans to {address} answered "
             f"5xx ({pct(calls['rows'], calls['total'])}, 24 h), tolerated {spec['max_error_share']:.0%}: {spec['reason']}")
    for name, rows in sorted(errors.items()):
        count = sum(r["rows"] for r in rows)
        limit = ((live(name) or {}).get("budget") or {}).get("error_spans", 0)
        if count <= limit:
            continue
        classes = top(tally([dict(r, short=r["class"][:60]) for r in rows], "short", lambda _: True))
        example = mask(max(rows, key=lambda r: r["rows"])["name"])
        add("error-class", name, f"{count} error spans (24 h) outside the {DEPLOY_MINUTES} min after a deploy: "
            f"{classes}; e.g. span {example!r}",
            count, "spans/24h", limit)

    for row in snap.get("routes", []):
        name, total, route = row["service"], row["total"], row["route"]
        # a route holds a path; a bare method (a proxy's span name) names no route
        if retired(name) or total < ROUTE_MIN_SPANS or "/" not in route:
            continue
        share = row["rows"] / total
        if share > ROUTE_SHARE:
            add("route-share", name, f"{mask(route)!r} is {row['rows']} of {total} server spans ({pct(row['rows'], total)}, 24 h)",
                share, "share", ROUTE_SHARE)

    failed = {}
    for row in snap.get("alert_errors", []):
        if row["alert"] is not None:  # None: the alert was deleted since, so there is nothing left to repair
            types = failed.setdefault(row["alert"], {})
            types[row["type"]] = types.get(row["type"], 0) + row["count"]
    for alert, types in sorted(failed.items()):
        counts = ", ".join(f"{t} x {n}" for t, n in sorted(types.items(), key=lambda kv: (-kv[1], kv[0])))
        findings.append(Finding("alert-error", alert, f"{counts} in {ALERT_ERROR_DAYS} d", "vps",
                                sum(types.values()), f"errors/{ALERT_ERROR_DAYS}d", 0))

    silenced = postgres.get("ignore") or {}
    for row in snap.get("tables", []):
        if row["rows"] < SCAN_MIN_ROWS or not row["scans"] or row["read"] / row["scans"] < SCAN_MIN_READ:
            continue
        per_day = row["per_day"]
        if per_day <= SCANS_PER_DAY:
            continue
        table = ".".join(p for p in (row["database"], row["schema"], row["table"]) if p)
        repo, entries = postgres_owner(registry, postgres.get("owners") or {}, row["database"], row["schema"])
        where = f"{row['server']}:{table}"
        reason = silenced.get(where)
        if reason is None and entries and all("seq-scan" in (e.get("ignore") or {}) for e in entries):
            reason = entries[0]["ignore"]["seq-scan"]
        if reason is not None:
            skip("seq-scan", where, reason)
            continue
        findings.append(Finding(
            "seq-scan", row["server"],
            f"table {table} ({row['rows']} rows): {per_day:.0f} sequential scans a day {row['window']}, "
            f"{row['read'] // row['scans']} rows read per scan since the reset",
            repo, per_day, "scans/day", SCANS_PER_DAY, subject=table))
    return findings


def summary(findings):
    counts = {rule: 0 for rule in RULES}
    for f in findings:
        counts[f.rule] += 1
    width = max(len(r) for r in RULES)
    lines = [f"{'rule':<{width}}  findings"]
    lines += [f"{r:<{width}}  {n}" for r, n in counts.items()]
    lines.append(f"{'total':<{width}}  {len(findings)}")
    return "\n".join(lines)


def seed_budgets(snap):
    """Seed helper: budget values from the live 7-day averages (3x), printed per service."""
    logs = {r["service"]: r for r in snap["logs"]}
    for row in snap["activity"]:
        if row["signal"] not in SIGNALS:
            continue
        per_day = max(100, 3 * row["rows7d"] / 7)  # a floor: a near-silent service has no meaningful average
        unit = 10 ** max(0, int(math.log10(max(per_day, 1))) - 1)
        extra = ""
        log = logs.get(row["service"])
        if row["signal"] == "logs" and log and log["total"]:
            share = log["untraced"] / log["total"]
            extra = f"  untraced_logs: {min(1.0, math.ceil((share + 0.05) / 0.05) * 0.05):.2f}"
        print(f"{row['service']}\t{row['signal']}: {math.ceil(per_day / unit) * unit}{extra}")
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(description="Lint the telemetry registry against prod ClickHouse.")
    ap.add_argument("--registry", default=REGISTRY)
    ap.add_argument("--ssh", default=os.environ.get("TELEMETRY_LINT_SSH", "ssh vps"),
                    help="command that reaches the VPS shell (default: ssh vps)")
    # the client binaries of the mini's server (PG_DEV_BIN as in scripts/lib-pg-dev.sh): a LaunchAgent's PATH may lack them
    client = os.path.join(os.environ.get("PG_DEV_BIN", "/opt/homebrew/opt/postgresql@18/bin"), "psql")
    ap.add_argument("--psql", default=os.environ.get("TELEMETRY_LINT_PSQL", f"{client} -h /tmp"),
                    help="psql that reaches the mini's Postgres (default: PG_DEV_BIN/psql -h /tmp)")
    ap.add_argument("--scan-state", default=os.path.expanduser("~/.local/state/telemetry-lint/scans.json"),
                    help="where the sequential-scan readings are kept between runs")
    ap.add_argument("--no-drift", action="store_true", help="skip the alert/dashboard drift rule")
    ap.add_argument("--probe", action="store_true", help="exit 0 on findings (the factory reads finding lines only then)")
    ap.add_argument("--seed-budgets", action="store_true",
                    help="helper for setting ceilings: print 3x the 7-day daily average per service and signal, then exit")
    args = ap.parse_args(argv)

    registry = load_registry(args.registry)
    try:
        snap = clickhouse(args.ssh, standard_services(registry), named_upstreams(registry))
        if args.seed_budgets:
            return seed_budgets(snap)
        snap["alert_errors"] = alert_errors(args.ssh)
        snap["tables"] = postgres_tables(args.ssh, args.psql)
        drift = None if args.no_drift else (hyperdx_names(), exported_names())
    except ProbeError as exc:
        print(f"telemetry-lint: {exc}", file=sys.stderr)
        return 2

    skipped = []
    now = datetime.datetime.now(datetime.timezone.utc).timestamp()
    scan_rates(snap["tables"], args.scan_state, now)
    findings = evaluate(registry, snap, now, drift, load_postgres(args.registry), skipped)
    for f in findings:
        print(f.line())
    if findings:
        print()
    for line in skipped:
        print(line)
    print(summary(findings))
    return 1 if findings and not args.probe else 0


if __name__ == "__main__":
    sys.exit(main())
