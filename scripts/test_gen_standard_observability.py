"""Unit tests for scripts/gen-standard-observability.py over a fixture registry."""

import contextlib
import glob
import importlib.util
import io
import json
import os
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("gen_standard", os.path.join(HERE, "gen-standard-observability.py"))
gen = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gen)

MARKED = "  - { name: demo-server, namespace: demo, host: vps, env: prod, repo: demo-repo, signals: [traces], standard: basalt-server }\n"
UNMARKED = "  - { name: other-server, namespace: demo, host: vps, env: prod, repo: demo-repo, signals: [traces] }\n"
DASHBOARD = "dashboards/demo-server-standard.json"
ERRORS = "alerts/demo-server-errors-3-15m.json"
LOOP = "alerts/demo-server-event-loop-lag-250ms-30m.json"
SILENT = "alerts/demo-server-silent-10m.json"
FILES = sorted([DASHBOARD, ERRORS, LOOP, SILENT])


class Generator(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = tmp.name
        self.out = os.path.join(self.dir, "observability")
        self.registry = self.write_registry(MARKED + UNMARKED)

    def write_registry(self, entries):
        path = os.path.join(self.dir, "services.yaml")
        with open(path, "w") as f:
            f.write("services:\n" + entries)
        return path

    def run_gen(self, *flags):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = gen.main(["--registry", self.registry, "--out", self.out, *flags])
        return code, out.getvalue() + err.getvalue()

    def written(self):
        return {os.path.relpath(p, self.out): open(p, "rb").read() for p in glob.glob(os.path.join(self.out, "*", "*.json"))}

    def load(self, path):
        with open(os.path.join(self.out, path)) as f:
            return json.load(f)

    def test_marked_entry_yields_one_dashboard_and_three_alerts(self):
        self.assertEqual(self.run_gen()[0], 0)
        self.assertEqual(sorted(self.written()), FILES)
        dashboard = self.load(DASHBOARD)
        self.assertEqual(dashboard["name"], "demo-server (standard)")
        tiles = {t["name"] for t in dashboard["tiles"]}
        errors, loop, silent = self.load(ERRORS), self.load(LOOP), self.load(SILENT)
        self.assertEqual(errors["name"], "demo-server errors >= 3 (15m)")
        self.assertEqual(loop["name"], "demo-server event loop lag > 250ms (30m)")
        self.assertEqual(silent["name"], "demo-server silent (10m)")
        for alert in (errors, loop, silent):
            self.assertEqual(alert["dashboard"], dashboard["name"])
            self.assertIn(alert["tile"], tiles)
        self.assertEqual(len({t["id"] for t in dashboard["tiles"]}), len(dashboard["tiles"]))
        for content in self.written().values():
            self.assertNotIn(b"__SERVICE__", content)
            self.assertNotIn(b"__ENV__", content)
            self.assertNotIn(b"other-server", content)

    def test_two_runs_are_byte_identical(self):
        self.run_gen()
        first = self.written()
        self.run_gen()
        self.assertEqual(self.written(), first)

    def test_unmarked_and_retired_entries_yield_nothing(self):
        self.registry = self.write_registry(UNMARKED + MARKED.replace("env: prod", "env: prod, status: retired"))
        self.assertEqual(self.run_gen()[0], 0)
        self.assertEqual(self.written(), {})
        self.assertEqual(self.run_gen("--check")[0], 0)

    def test_check_fails_on_a_hand_edit_and_a_missing_file(self):
        self.assertEqual(self.run_gen("--check")[0], 1)
        self.run_gen()
        self.assertEqual(self.run_gen("--check")[0], 0)
        path = os.path.join(self.out, ERRORS)
        with open(path) as f:
            text = f.read()
        with open(path, "w") as f:
            f.write(text.replace('"threshold": 3', '"threshold": 30'))
        code, output = self.run_gen("--check")
        self.assertEqual(code, 1)
        self.assertIn("differs: " + ERRORS, output)
        os.remove(path)
        self.assertIn("missing: " + ERRORS, self.run_gen("--check")[1])

    def test_unmarking_makes_the_files_stale_and_generate_removes_them(self):
        self.run_gen()
        self.registry = self.write_registry(UNMARKED)
        code, output = self.run_gen("--check")
        self.assertEqual(code, 1)
        self.assertIn("stale: " + DASHBOARD, output)
        self.assertEqual(self.run_gen()[0], 0)
        self.assertEqual(self.written(), {})

    def test_hand_written_file_with_a_generated_name_is_never_overwritten(self):
        os.makedirs(os.path.join(self.out, "alerts"))
        path = os.path.join(self.out, "alerts", "by-hand.json")
        with open(path, "w") as f:
            json.dump({"name": "demo-server errors >= 3 (15m)", "tags": ["demo"]}, f)
        code, output = self.run_gen()
        self.assertEqual(code, 2)
        self.assertIn("hand-written", output)
        self.assertEqual(sorted(self.written()), ["alerts/by-hand.json"])

    def test_unknown_standard_and_unsafe_value_are_refused(self):
        for bad in (MARKED.replace("standard: basalt-server", "standard: other"),
                    MARKED.replace("name: demo-server", 'name: "demo\'server"')):
            self.registry = self.write_registry(bad)
            self.assertEqual(self.run_gen()[0], 2, bad)

    def test_routes_name_every_alert_and_the_repo(self):
        output = self.run_gen("--routes")[1].splitlines()
        self.assertEqual(output, [
            'factory door route-set --source hyperdx --monitor "demo-server errors >= 3 (15m)" --repo demo-repo',
            'factory door route-set --source hyperdx --monitor "demo-server silent (10m)" --repo demo-repo',
            'factory door route-set --source hyperdx --monitor "demo-server event loop lag > 250ms (30m)" --repo demo-repo',
        ])

    def test_latency_and_volume_tiles_leave_headless_chrome_out(self):
        self.run_gen()
        queries = {t["name"]: t["config"]["sqlTemplate"] for t in self.load(DASHBOARD)["tiles"] if "sqlTemplate" in t["config"]}
        screenshots = "SpanAttributes['user_agent.name'] != 'HeadlessChrome'"
        self.assertIn(screenshots, queries["Requests per minute"])
        self.assertIn(screenshots, queries["p95 latency by route (ms), 8 busiest routes"])
        self.assertNotIn(screenshots, queries["Error rate (%): requests answered with a 5xx or an error"])

    def test_error_logs_scope_threshold_and_window_shape_the_alert(self):
        fields = "standard: basalt-server, error_scope: logs, error_events: [app.lost], error_threshold: 1, error_window: 1h"
        self.registry = self.write_registry(MARKED.replace("standard: basalt-server", fields) + UNMARKED)
        self.assertEqual(self.run_gen()[0], 0)
        path = ERRORS.replace("3-15m", "1-1h")
        alert = self.load(path)
        self.assertEqual((alert["threshold"], alert["interval"]), (1, "1h"))
        self.assertIn("1 or more error logs or app.lost in 1 hour.", alert["note"])
        tile = next(t for t in self.load(DASHBOARD)["tiles"] if t["name"] == alert["tile"])
        self.assertEqual(tile["config"]["source"], "Logs")
        self.assertIn("LogAttributes['event.name'] IN ('app.lost')", tile["config"]["select"][0]["where"])

    def test_error_events_without_the_logs_scope_are_refused(self):
        fields = "standard: basalt-server, error_events: [app.lost]"
        self.registry = self.write_registry(MARKED.replace("standard: basalt-server", fields) + UNMARKED)
        self.assertEqual(self.run_gen()[0], 2)

    def test_error_scope_counts_every_error_span_unless_inbound(self):
        tile = "demo-server errors (error spans or 5xx; count)"
        self.run_gen()
        self.assertNotIn("Client", {t["name"]: t for t in self.load(DASHBOARD)["tiles"]}[tile]["config"]["select"][0]["where"])
        self.assertIn("3 or more error spans or 5xx", self.load(ERRORS)["note"])
        select = {t["name"]: t for t in self.load(DASHBOARD)["tiles"]}[tile]["config"]["select"][0]
        self.assertEqual((select["aggFn"], select["valueExpression"]), ("count", ""))
        self.registry = self.write_registry(MARKED.replace("standard: basalt-server", "standard: basalt-server, error_scope: inbound") + UNMARKED)
        self.assertEqual(self.run_gen()[0], 0)
        tile = "demo-server errors (failed traces; count)"
        self.assertEqual(self.load(ERRORS)["tile"], tile)
        select = {t["name"]: t for t in self.load(DASHBOARD)["tiles"]}[tile]["config"]["select"][0]
        # One failed job run marks several nested spans of one trace; three failing requests are three traces.
        self.assertEqual((select["aggFn"], select["valueExpression"]), ("count_distinct", "TraceId"))
        where = select["where"]
        self.assertIn("AND SpanKind != 'Client' AND (StatusCode = 'Error'", where)
        self.assertIn("3 or more failed traces", self.load(ERRORS)["note"])
        self.registry = self.write_registry(MARKED.replace("standard: basalt-server", "standard: basalt-server, error_scope: both"))
        self.assertEqual(self.run_gen()[0], 2)

    def test_committed_files_match_the_shipped_registry(self):
        self.assertEqual(gen.differences(gen.expected_files(gen.REGISTRY), gen.OUT), [])


if __name__ == "__main__":
    unittest.main()
