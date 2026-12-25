"""Unit tests for scripts/telemetry-lint.py: rules over a synthetic snapshot, no ClickHouse."""

import contextlib
import importlib.util
import io
import json
import os
import re
import shlex
import tempfile
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("telemetry_lint", os.path.join(HERE, "telemetry-lint.py"))
lint = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lint)

NOW = 1_800_000_000


def entry(name="svc", **kw):
    base = {"name": name, "namespace": "p", "host": "vps", "env": "prod", "repo": "owner", "signals": ["traces", "logs"]}
    base.update(kw)
    return base


def attr(service="svc", signal="traces", env="prod", ns="p", version="abc1234", host="vps", rows=100):
    return {"signal": signal, "service": service, "env": env, "ns": ns, "version": version, "host": host, "rows": rows}


def act(service="svc", signal="traces", rows7d=700, rows24h=100, last=NOW - 60):
    return {"signal": signal, "service": service, "rows7d": rows7d, "rows24h": rows24h, "last": last}


def fake_ssh(alert_history):
    """An ssh that answers the alert-history command with `alert_history` and every other query with nothing."""
    script = f'case "$0" in *mongo*) printf "%s\\n" {shlex.quote(alert_history)};; *) cat >/dev/null;; esac'
    return f"sh -c {shlex.quote(script)}"


def run(entries, activity=(), attrs=(), logs=(), drift=None, standard=()):
    registry = {e["name"]: e for e in entries}
    snap = {"activity": list(activity), "attrs": list(attrs), "logs": list(logs), "standard": list(standard)}
    return lint.evaluate(registry, snap, NOW, drift)


def rules(findings):
    return sorted((f.rule, f.service) for f in findings)


class Rules(unittest.TestCase):
    def test_clean_service_has_no_findings(self):
        found = run([entry()], [act(), act(signal="logs")], [attr(), attr(signal="logs")],
                    [{"service": "svc", "total": 1000, "empty_body": 0, "untraced": 0}])
        self.assertEqual(found, [])

    def test_unregistered_service(self):
        found = run([entry()], [act(), act(service="stranger")])
        self.assertEqual([(f.rule, f.service, f.repo) for f in found if f.rule == "unregistered"],
                         [("unregistered", "stranger", "vps")])

    def test_silent_signal_and_expected_none(self):
        stale = [act(last=NOW - 25 * 3600), act(signal="logs")]
        self.assertEqual(rules(run([entry()], stale)), [("silent", "svc")])
        self.assertEqual(run([entry(expected="none")], stale), [])
        self.assertEqual(run([entry(expected=["logs"])], stale), [])
        missing = run([entry()], [act()])
        self.assertIn("no logs in 7 d", missing[0].measured)

    def test_retired_service_is_skipped(self):
        self.assertEqual(run([entry(status="retired")], [], [attr(env="")]), [])

    def test_environment(self):
        for env, want in (("", 1), ("production", 1), ("test", 1), ("dev", 1), ("prod", 0)):
            found = [f for f in run([entry()], [act(), act(signal="logs")], [attr(env=env)]) if f.rule == "environment"]
            self.assertEqual(len(found), want, env)
        dev_only = run([entry(env="dev")], [act(), act(signal="logs")], [attr(env="dev", version="local")])
        self.assertEqual(dev_only, [])

    def test_namespace_version_host(self):
        found = run([entry()], [act(), act(signal="logs")],
                    [attr(ns="", version="local", host="bbeab9c3e8bd")])
        self.assertEqual(rules(found), [("host", "svc"), ("namespace", "svc"), ("version", "svc")])
        self.assertEqual(rules(run([entry()], [act(), act(signal="logs")], [attr(version="0.0.0", host="")])),
                         [("host", "svc"), ("version", "svc")])

    def test_client_host_may_be_unset_and_dev_version_is_free(self):
        found = run([entry(host="client")], [act(), act(signal="logs")], [attr(host="")])
        self.assertEqual(found, [])
        found = run([entry(env="dev")], [act(), act(signal="logs")], [attr(env="dev", version="")])
        self.assertEqual(found, [])

    def test_client_stale_bundles_count_by_share(self):
        acts = [act(), act(signal="logs")]
        trickle = [attr(env="", version="", host="", rows=10), attr(host="", rows=19530)]
        self.assertEqual(run([entry(host="client")], acts, trickle), [])
        wave = [attr(env="", version="", host="", rows=300), attr(host="", rows=700)]
        self.assertEqual(rules(run([entry(host="client")], acts, wave)), [("environment", "svc"), ("version", "svc")])
        server = [attr(env="", version="", rows=10), attr(rows=19530)]
        self.assertEqual(rules(run([entry()], acts, server)), [("environment", "svc"), ("version", "svc")])

    def test_empty_body_threshold(self):
        base = {"service": "svc", "total": 1000, "untraced": 0}
        self.assertEqual(run([entry()], [act(), act(signal="logs")], [], [dict(base, empty_body=10)]), [])
        found = run([entry()], [act(), act(signal="logs")], [], [dict(base, empty_body=11)])
        self.assertEqual(rules(found), [("body-empty", "svc")])

    def test_untraced_budget_applies_only_when_set(self):
        row = {"service": "svc", "total": 100, "empty_body": 0, "untraced": 60}
        a = [act(), act(signal="logs")]
        self.assertEqual(run([entry()], a, [], [row]), [])
        self.assertEqual(run([entry(budget={"untraced_logs": 0.6})], a, [], [row]), [])
        self.assertEqual(rules(run([entry(budget={"untraced_logs": 0.5})], a, [], [row])), [("untraced-logs", "svc")])

    def test_volume_budget(self):
        a = [act(rows24h=1001), act(signal="logs")]
        self.assertEqual(rules(run([entry(budget={"traces": 1000})], a)), [("volume", "svc")])
        self.assertEqual(run([entry(budget={"traces": 1001})], a), [])
        self.assertEqual(run([entry()], a), [])

    def test_failed_delivery_of_an_alert_that_is_ok_again(self):
        # the rows come from the history: the alert's own executionErrors is empty by the time the lint runs
        history = json.dumps([
            {"alert": "svc errors >= 3 (15m)", "type": "WEBHOOK_ERROR", "count": 3},
            {"alert": "svc errors >= 3 (15m)", "type": "QUERY_ERROR", "count": 1},
            {"alert": None, "type": "WEBHOOK_ERROR", "count": 9},
        ])
        rows = lint.alert_errors(fake_ssh(history))
        found = lint.evaluate({}, {"activity": [], "attrs": [], "logs": [], "alert_errors": rows}, NOW)
        self.assertEqual([(f.rule, f.repo, f.value, f.measured) for f in found],
                         [("alert-error", "vps", 4, "WEBHOOK_ERROR x 3, QUERY_ERROR x 1 in 7 d")])

    def test_unreadable_alert_history_is_a_probe_error(self):
        for ssh in ("false", "true", fake_ssh("not json")):
            with self.assertRaises(lint.ProbeError):
                lint.alert_errors(ssh)

    def test_drift(self):
        drift = (({"A", "P"}, {"x"}), ({"A", "R"}, {"x"}))
        found = run([], [], drift=drift)
        self.assertEqual(len(found), 2)
        self.assertIn("'P' is in prod", found[0].measured)
        self.assertIn("'R' is in observability/", found[1].measured)

    def test_standard_names_of_a_marked_service(self):
        a = [act(), act(signal="logs")]
        marked = entry(standard="basalt-server")
        good = {"service": "svc", "server_spans": 50, "routed": 40, "uptime": 1440}

        def found(rows, e=marked):
            return [f for f in run([e], a, standard=rows) if f.rule == "standard-names"]

        self.assertEqual(found([good]), [])
        lacking = found([{"service": "svc", "server_spans": 50, "routed": 0, "uptime": 0}])
        self.assertEqual([f.repo for f in lacking], ["owner", "owner"])
        self.assertIn("(50 server spans)", lacking[0].measured)
        self.assertIn("process.uptime", lacking[1].measured)
        self.assertEqual(len(found([])), 2)
        self.assertEqual(len(found([dict(good, uptime=0)])), 1)
        self.assertEqual(found([], entry()), [])
        self.assertEqual(found([], entry(standard="basalt-server", status="retired")), [])
        self.assertEqual(found([], dict(marked, ignore={"standard-names": "moving next week"})), [])

    def test_ignore_silences_one_rule_for_one_service(self):
        attrs = [attr(env=""), attr(service="other", env="")]
        entries = [entry(), entry("other")]
        a = [act(), act(signal="logs"), act("other"), act("other", "logs")]
        self.assertEqual(rules(run(entries, a, attrs)), [("environment", "other"), ("environment", "svc")])
        entries[0]["ignore"] = {"environment": "third-party image"}
        self.assertEqual(rules(run(entries, a, attrs)), [("environment", "other")])


class Parse(unittest.TestCase):
    def test_quoted_64bit_counts_become_ints(self):
        snap = lint.parse_rows('{"q":"attrs","signal":"logs","service":"s","env":"","ns":"","version":"","host":"","rows":"7"}\n'
                               '{"q":"activity","signal":"logs","service":"s","rows7d":"70","rows24h":"10","last":"1800000000"}\n')
        self.assertEqual(snap["attrs"][0]["rows"], 7)
        self.assertEqual((snap["activity"][0]["rows7d"], snap["activity"][0]["last"]), (70, 1800000000))

    def read_with(self, stdout):
        """clickhouse() against a stand-in for `ssh vps` that prints stdout (the remote command lands in $0)."""
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl") as f:
            f.write(stdout)
            f.flush()
            return lint.clickhouse(f"sh -c 'cat >/dev/null; cat {f.name}'")

    def test_truncated_or_unparseable_read_is_a_probe_error(self):
        row = '{"q":"logs","service":"s","total":"1","empty_body":"0","untraced":"0"}\n'
        self.assertEqual(len(self.read_with(row)["logs"]), 1)
        with self.assertRaises(lint.ProbeError):
            self.read_with(row * (lint.LIMITS["logs"] + 1))
        with self.assertRaises(lint.ProbeError):
            self.read_with("not json\n")

    def test_dev_version_is_bad_on_a_prod_service(self):
        found = run([entry()], [act(), act(signal="logs")], [attr(version="dev")])
        self.assertEqual(rules(found), [("version", "svc")])

    def test_owned_elsewhere_tags_come_from_hyperdx_sync(self):
        self.assertEqual(lint.owned_elsewhere_tags(), {"agw"})


class HyperDXKey(unittest.TestCase):
    def test_a_failing_curl_does_not_print_the_key(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake = os.path.join(tmp, "curl")
            with open(fake, "w") as f:
                f.write('#!/bin/sh\ncat >"$0.stdin"\necho "$@" >"$0.argv"\necho "curl: (22) refused" >&2\nexit 22\n')
            os.chmod(fake, 0o755)
            env = {"PATH": tmp + os.pathsep + os.environ["PATH"], "HYPERDX_PROD_ACCESS_KEY": "s3cret-key",
                   "HYPERDX_PROD_BASE_URL": "http://hyperdx.invalid"}
            with mock.patch.dict(os.environ, env), self.assertRaises(lint.ProbeError) as caught:
                lint.hyperdx_names()
            with open(fake + ".stdin") as f:
                self.assertEqual(f.read(), "Authorization: Bearer s3cret-key\n")
            with open(fake + ".argv") as f:
                self.assertNotIn("s3cret-key", f.read())
        self.assertIn("exit 22: curl: (22) refused", str(caught.exception))
        self.assertNotIn("s3cret-key", str(caught.exception))


FIXTURE = """
services:
  - { name: std-api, namespace: std, host: vps, env: prod, repo: std-repo, signals: [traces], standard: basalt-server }
  - { name: plain-api, namespace: plain, host: vps, env: prod, repo: plain-repo, signals: [traces] }
postgres:
  owners: { ledger: ledger-repo }
"""


def fixture():
    with tempfile.NamedTemporaryFile("w", suffix=".yaml") as f:
        f.write(FIXTURE)
        f.flush()
        return lint.load_registry(f.name), lint.load_postgres(f.name)


def span(name, route="", method="GET", status="200", rows=1, service="std-api"):
    return {"service": service, "name": name, "route": route, "method": method, "status": status, "rows": rows}


def table(**kw):
    base = {"server": "vps", "database": "", "schema": "plain", "table": "orders", "scans": 5000, "read": 5_000_000,
            "rows": 2000, "days": 10}
    base.update(kw)
    return base


# JSONEachRow as ClickHouse answers the standing queries (64-bit counts quoted).
RECORDED = "\n".join([
    '{"q":"names","service":"std-api","name":"GET /orders/4711","route":"","method":"GET","status":"200","rows":"9"}',
    '{"q":"uptime","service":"plain-api","rows":"3"}',
    '{"q":"errors","service":"plain-api","class":"TimeoutError","name":"GET https://x.test/a","rows":"12"}',
    '{"q":"errors","service":"plain-api","class":"HTTP 502","name":"GET /o","rows":"3"}',
    '{"q":"routes","service":"plain-api","total":"1000","route":"GET /orders","rows":"700"}',
]) + "\n"


def findings(snap, skipped=None, registry=None, postgres=None):
    reg, pg = fixture()
    full = {"activity": [], "attrs": [], "logs": [], **snap}
    return lint.evaluate(registry or reg, full, NOW, None, postgres or pg, skipped)


def of(rule, found):
    return [f for f in found if f.rule == rule]


def parsed(finding):
    """The finding line as the factory's contract reads it (software-factory docs/hygiene.md)."""
    line = finding.line()
    assert line.startswith("FACTORY-FINDING "), line
    body = json.loads(line[len("FACTORY-FINDING "):])
    assert set(body) == {"key", "repo", "figure", "fixed", "evidence"}, body
    assert re.fullmatch(r"[a-z0-9][a-z0-9._-]{0,63}", body["key"]), body["key"]
    assert body["repo"] and 0 < len(body["evidence"]) <= 240
    assert set(body["figure"]) == {"value", "unit"} and 0 < len(body["figure"]["unit"]) <= 16
    value, op, bound = body["figure"]["value"], body["fixed"]["op"], body["fixed"]["value"]
    met = {"<": value < bound, "<=": value <= bound, ">": value > bound, ">=": value >= bound}[op]
    assert not met, f"a printed finding must not meet its fixed value: {body}"
    return body


def figure(finding):
    body = parsed(finding)
    return body["repo"], body["figure"]["value"], body["fixed"]["op"], body["fixed"]["value"]


class Standing(unittest.TestCase):
    def snapshot(self, **extra):
        return {**lint.parse_rows(RECORDED), **extra}

    def test_standard_rules_do_nothing_without_the_marker(self):
        registry, _ = fixture()
        del registry["std-api"]["standard"]
        found = findings(self.snapshot(), registry=registry)
        self.assertEqual(of("route-name", found) + of("uptime", found), [])
        self.assertEqual(lint.standard_services(registry), [])
        self.assertEqual(len(lint.build_queries()), len(lint.build_queries(["std-api"])) - 2)

    def test_route_name(self):
        found = of("route-name", findings(self.snapshot()))
        self.assertEqual([figure(f) for f in found], [("std-repo", 9, "<=", 0)])
        self.assertIn("'GET /orders/{value}'", found[0].measured)
        self.assertNotIn("4711", found[0].line())
        for good in (span("GET /orders/:id", "/orders/:id"), span("POST /orders", "/orders", "POST"),
                     span("GET", status="404"), span("GET /v1/x-y")):
            self.assertIsNone(lint.bad_span_name(good), good)
        for bad in (span("GET"), span("orders.list"), span("GET /orders?id=1"), span("GET /a", "/b"),
                    span("GET /s/3f2b8c1d9e0a4b6c8d7e"), span("GET /u/someone@example.com")):
            self.assertIsNotNone(lint.bad_span_name(bad), bad)
        self.assertEqual(lint.mask("GET /s/abcDEF0123456789abcDEF01?t=1"), "GET /s/{value}")

    def test_uptime(self):
        found = of("uptime", findings(self.snapshot()))
        self.assertEqual([(f.service, figure(f)) for f in found], [("std-api", ("std-repo", 0, ">=", 1))])
        beating = self.snapshot(uptime=[{"service": "std-api", "rows": 10}])
        self.assertEqual(of("uptime", findings(beating)), [])

    def test_error_class(self):
        found = of("error-class", findings(self.snapshot()))
        self.assertEqual([figure(f) for f in found], [("plain-repo", 15, "<=", 0)])
        self.assertIn("'TimeoutError' x 12", found[0].measured)
        stranger = {"errors": [{"service": "nobody", "class": "E", "name": "n", "rows": 1}]}
        self.assertEqual(of("error-class", findings(stranger))[0].repo, "vps")

    def test_error_class_budget(self):
        registry, _ = fixture()
        registry["plain-api"]["budget"] = {"error_spans": 2}
        for count in (1, 2, 3):
            with self.subTest(count=count):
                snap = {"errors": [{"service": "plain-api", "class": "E", "name": "n", "rows": count}]}
                found = of("error-class", findings(snap, registry=registry))
                self.assertEqual([figure(f) for f in found], [] if count <= 2 else [("plain-repo", 3, "<=", 2)])

    def test_upstream_5xx_tolerated_up_to_its_share(self):
        registry, _ = fixture()
        registry["plain-api"]["upstreams"] = {"up.test": {"max_error_share": 0.2, "reason": "flaky vendor"}}

        def error(rows, status="504", address="up.test"):
            return {"service": "plain-api", "class": f"HTTP {status}", "address": address, "status": status,
                    "name": "GET up", "rows": rows}

        def counted(errors, failed, skipped=None):
            snap = {"errors": errors,
                    "upstreams": [{"service": "plain-api", "address": "up.test", "total": 100, "rows": failed}]}
            return [f.value for f in of("error-class", findings(snap, skipped, registry))]

        skipped = []
        self.assertEqual(counted([error(5)], 5), [])  # below the share
        self.assertEqual(counted([error(15), error(5, "500")], 20, skipped), [])  # at the share
        self.assertEqual(skipped, ["skipped error-class plain-api: 20 error spans left out: 20 of 100 client spans "
                                   "to up.test answered 5xx (20.0 %, 24 h), tolerated 20%: flaky vendor"])
        skipped = []
        self.assertEqual(counted([error(21)], 21, skipped), [21])  # above it
        self.assertEqual(skipped, [])
        left = error(4)
        for other in (error(2, "404"), error(2, address="other.test"), error(2, "500", address="")):
            self.assertEqual(counted([left, other], 4), [2], other)  # a 4xx, another host, the service's own span
        # without the totals of the upstream nothing is left out
        self.assertEqual(of("error-class", findings({"errors": [left]}, registry=registry))[0].value, 4)

    def test_upstream_query_runs_only_for_a_named_upstream(self):
        registry, _ = fixture()
        self.assertEqual(lint.named_upstreams(registry), [])
        registry["plain-api"]["upstreams"] = {"up.test": {"max_error_share": 0.2, "reason": "r"}}
        pairs = lint.named_upstreams(registry)
        self.assertEqual(pairs, [("plain-api", "up.test")])
        self.assertEqual(len(lint.build_queries(upstreams=pairs)), len(lint.build_queries()) + 1)
        self.assertIn("IN (('plain-api', 'up.test'))", lint.build_queries(upstreams=pairs)[-1])
        registry["plain-api"]["status"] = "retired"
        self.assertEqual(lint.named_upstreams(registry), [])

    def test_error_classes_split_over_addresses_are_summed(self):
        rows = [{"service": "plain-api", "class": "HTTP 500", "address": a, "status": "500", "name": "n", "rows": 2}
                for a in ("a.test", "b.test")]
        self.assertIn("'HTTP 500' x 4", of("error-class", findings({"errors": rows}))[0].measured)

    def test_route_share(self):
        found = of("route-share", findings(self.snapshot()))
        self.assertEqual([figure(f) for f in found], [("plain-repo", 0.7, "<=", 0.5)])
        for total, route, rows in ((1000, "GET /orders", 500), (99, "GET /orders", 99), (1000, "POST", 900)):
            row = {"service": "plain-api", "total": total, "route": route, "rows": rows}
            self.assertEqual(of("route-share", findings({"routes": [row]})), [], row)

    def test_seq_scan_owners_and_thresholds(self):
        rows = [table(per_day=500.0, window="w"),
                table(server="mini", database="shared", schema="ledger", table="Records", per_day=101.0, window="w"),
                table(server="mini", database="other", schema="other", per_day=200.0, window="w"),
                table(table="quiet", per_day=100.0, window="w"),
                table(table="small", rows=999, per_day=500.0, window="w"),
                table(table="indexed", read=5000, per_day=500.0, window="w")]
        found = findings({"tables": rows})
        self.assertEqual([figure(f) for f in of("seq-scan", found)],
                         [("plain-repo", 500.0, "<=", 100), ("ledger-repo", 101.0, "<=", 100), ("vps", 200.0, "<=", 100)])
        self.assertEqual(len({f.key for f in found}), len(found))
        self.assertEqual(of("seq-scan", found)[0].key, "seq-scan.vps.plain.orders")

    def test_ignore_skips_with_its_reason(self):
        registry, postgres = fixture()
        registry["plain-api"]["ignore"] = {"error-class": "known upstream", "seq-scan": "tiny"}
        postgres["ignore"] = {"mini:other.other.orders": "report table"}
        skipped = []
        rows = [table(per_day=500.0, window="w"),
                table(server="mini", database="other", schema="other", per_day=500.0, window="w")]
        found = findings(self.snapshot(tables=rows), skipped, registry, postgres)
        self.assertEqual(of("error-class", found) + of("seq-scan", found), [])
        self.assertEqual(skipped, ["skipped error-class plain-api: known upstream",
                                   "skipped seq-scan vps:plain.orders: tiny",
                                   "skipped seq-scan mini:other.other.orders: report table"])

    def test_scan_rates_use_the_reading_a_day_old(self):
        with tempfile.TemporaryDirectory() as d:
            state = os.path.join(d, "s", "scans.json")
            first = [table(scans=5000, days=10)]
            lint.scan_rates(first, state, NOW)
            self.assertEqual(first[0]["per_day"], 500)
            week = [table(scans=5070, days=17)]
            lint.scan_rates(week, state, NOW + 7 * 86400)
            self.assertAlmostEqual(week[0]["per_day"], 10)
            reset = [table(scans=300, days=0.5)]
            lint.scan_rates(reset, state, NOW + 8 * 86400)
            self.assertEqual(reset[0]["per_day"], 300)
            # a reset the count has already passed is seen by the statistics' age
            passed = [table(scans=2000, days=7)]
            lint.scan_rates(passed, state, NOW + 15 * 86400 + 1)
            self.assertAlmostEqual(passed[0]["per_day"], 2000 / 7)

    def test_truncated_table_read_is_a_probe_error(self):
        with self.assertRaises(lint.ProbeError):
            lint.table_rows(["{}"] * (lint.TABLE_LIMIT + 1), "vps", "")

    def test_keys_stay_distinct_and_short(self):
        a, b = lint.finding_key("drift", "observability", "alert A B"), lint.finding_key("drift", "observability", "alert a-b")
        self.assertNotEqual(a, b)
        long = [lint.finding_key("seq-scan", "mini", "x" * 80 + end) for end in "ab"]
        self.assertEqual((len(set(long)), max(map(len, long))), (2, 64))

    def test_volume_carries_figure_ceiling_and_window(self):
        found = run([entry(budget={"traces": 1000})], [act(rows24h=1001), act(signal="logs")])
        self.assertEqual(figure(found[0]), ("owner", 1001, "<=", 1000))
        self.assertIn("24 h", found[0].measured)

    def test_every_old_rule_prints_a_contract_line(self):
        found = run([entry(budget={"traces": 1, "untraced_logs": 0.1}), entry("gone")],
                    [act(last=NOW - 30 * 3600), act(service="stranger"), act("gone", last=NOW - 60)],
                    [attr(env="", ns="", version="local", host=""), attr(env="dev")],
                    [{"service": "svc", "total": 100, "empty_body": 50, "untraced": 60}], (({"A"}, set()), (set(), {"b c"})))
        self.assertEqual({f.rule for f in found}, set(lint.RULES[:9]) | {"drift"})
        marked = run([entry(standard="basalt-server")], [act(), act(signal="logs")])
        self.assertEqual(sorted(parsed(f)["key"] for f in marked if f.rule == "standard-names"),
                         ["standard-names.svc.gauge", "standard-names.svc.spans"])
        self.assertEqual(len({parsed(f)["key"] for f in found}), len(found))


class Exit(unittest.TestCase):
    def main(self, *args):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = lint.main(list(args))
        return code, out.getvalue()

    def test_unreadable_prod_is_exit_2_and_no_finding(self):
        for extra in ((), ("--probe",)):
            code, out = self.main("--ssh", "false", "--no-drift", *extra)
            self.assertEqual((code, out), (2, ""))

    def test_unreadable_postgres_is_exit_2_and_no_finding(self):
        # ssh answers ClickHouse with nothing; the mini's psql fails
        code, out = self.main("--ssh", fake_ssh("[]"), "--psql", "false", "--no-drift")
        self.assertEqual((code, out), (2, ""))

    def test_clean_exits_0_without_a_finding_line_and_probe_exits_0_with_them(self):
        with tempfile.TemporaryDirectory() as d:
            registry = os.path.join(d, "services.yaml")
            with open(registry, "w") as f:
                f.write("services: []\n")
            empty = ("--registry", registry, "--ssh", fake_ssh("[]"), "--psql", "true", "--no-drift",
                     "--scan-state", os.path.join(d, "scans.json"))
            code, out = self.main(*empty)
            self.assertEqual((code, "FACTORY-FINDING" in out), (0, False))
            with open(registry, "w") as f:
                f.write(FIXTURE)
            for extra, want in (((), 1), (("--probe",), 0)):
                code, out = self.main(*empty, *extra)
                self.assertEqual((code, "FACTORY-FINDING" in out), (want, True))


class Registry(unittest.TestCase):
    def test_shipped_registry_is_well_formed(self):
        registry = lint.load_registry(lint.REGISTRY)
        self.assertGreater(len(registry), 20)
        for name, e in registry.items():
            for key in ("namespace", "host", "env", "repo", "signals"):
                self.assertIn(key, e, f"{name} lacks {key}")
            self.assertIn(e.get("standard", lint.STANDARD), (lint.STANDARD,), f"{name}: unknown standard")
            expected = e.get("expected", "all")
            self.assertTrue(expected in ("all", "none") or set(expected) <= set(lint.SIGNALS), f"{name}: bad expected")
            for rule, reason in (e.get("ignore") or {}).items():
                self.assertIn(rule, lint.RULES, f"{name}: unknown rule {rule}")
                self.assertTrue(reason, f"{name}: ignore.{rule} needs a reason")
            for address, spec in (e.get("upstreams") or {}).items():
                self.assertEqual(set(spec), {"max_error_share", "reason"}, f"{name}: upstreams.{address}")
                self.assertTrue(0 < spec["max_error_share"] < 1, f"{name}: upstreams.{address} share")
                self.assertTrue(spec["reason"], f"{name}: upstreams.{address} needs a reason")
            for key, value in (e.get("budget") or {}).items():
                self.assertIn(key, (*lint.SIGNALS, "untraced_logs", "error_spans"), f"{name}: unknown budget key {key}")
                if key == "error_spans":
                    self.assertTrue(type(value) is int and value >= 0, f"{name}: error_spans must be a nonnegative integer")


if __name__ == "__main__":
    unittest.main()
