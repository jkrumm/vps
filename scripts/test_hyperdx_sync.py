"""hyperdx-sync.sh against a stand-in HyperDX: what it does with files the generator owns."""

import http.server
import json
import os
import shutil
import subprocess
import tempfile
import threading
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))


def tile(tile_id, name):
    return {"id": tile_id, "name": name, "config": {}}


class Fake(http.server.BaseHTTPRequestHandler):
    dashboards, alerts, webhooks, puts, posts, deletes = [], [], [], [], [], []
    refused = set()  # "METHOD name" or "GET kind" answered with 400
    throttled = set()  # "METHOD name" answered with 429 once
    unavailable = set()  # "METHOD name" answered with 503 once

    auth = []

    def log_message(self, *args):
        pass

    def parse_request(self):
        parsed = super().parse_request()
        if parsed:
            self.auth.append(self.headers.get("Authorization"))
        return parsed

    def reply(self, body, status=200):
        self.send_response(status)
        if status == 429:
            self.send_header("Retry-After", "1")
        self.end_headers()
        self.wfile.write(json.dumps(body).encode())

    def do_GET(self):
        kind = self.path.rsplit("/", 1)[-1]
        data = {"dashboards": self.dashboards, "alerts": self.alerts, "webhooks": self.webhooks}
        self.reply({"data": data.get(kind, [])}, 400 if f"GET {kind}" in self.refused else 200)

    def write(self, method, seen, answer):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        seen.append(body)
        key = f"{method} {body.get('name')}"
        if key in self.throttled:
            self.throttled.remove(key)
            return self.reply({}, 429)
        if key in self.unavailable:
            self.unavailable.remove(key)
            return self.reply({}, 503)
        self.reply(answer, 400 if key in self.refused else 200)

    def do_POST(self):
        if self.path.endswith("/validate"):
            self.write("VALIDATE", [], {"valid": True})
        else:
            self.write("POST", self.posts, {"data": {"id": "new"}})

    def do_PUT(self):
        self.write("PUT", self.puts, {})

    def do_DELETE(self):
        self.deletes.append(self.path)
        self.reply({})


class Sync(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = tmp.name
        os.makedirs(os.path.join(self.root, "scripts"))
        shutil.copy(os.path.join(HERE, "hyperdx-sync.sh"), os.path.join(self.root, "scripts"))
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Fake)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.base = f"http://127.0.0.1:{server.server_port}"
        Fake.dashboards, Fake.alerts, Fake.webhooks, Fake.puts, Fake.deletes = [], [], [], [], []
        Fake.posts, Fake.refused, Fake.throttled, Fake.auth = [], set(), set(), []
        Fake.unavailable = set()

    def alert_files(self, *names):
        folder = os.path.join(self.root, "observability", "alerts")
        os.makedirs(folder)
        for name in names:
            with open(os.path.join(folder, f"{name}.json"), "w") as f:
                json.dump({"name": name}, f)

    path_prefix = ""

    def sync(self, *args, check=True, key="test"):
        env = dict(os.environ, HYPERDX_PROD_ACCESS_KEY=key, HYPERDX_PROD_BASE_URL=self.base, no_proxy="*", HDX_API_PACE="0", HDX_API_WAIT="0")
        if self.path_prefix:
            env["PATH"] = self.path_prefix + os.pathsep + env["PATH"]
        script = os.path.join(self.root, "scripts", "hyperdx-sync.sh")
        return subprocess.run(["bash", script, *args], env=env, check=check, capture_output=True, text=True)

    def test_export_leaves_generated_files_to_the_generator(self):
        Fake.dashboards = [{"id": "d1", "name": "made", "tags": ["generated"], "tiles": []},
                           {"id": "d2", "name": "by hand", "tags": [], "tiles": []}]
        Fake.alerts = [{"id": "a1", "name": "made alert", "tags": ["generated"]},
                       {"id": "a2", "name": "hand alert", "tags": []}]
        self.sync("export", "prod")
        written = {kind: os.listdir(os.path.join(self.root, "observability", kind)) for kind in ("dashboards", "alerts")}
        self.assertEqual(written, {"dashboards": ["by-hand.json"], "alerts": ["hand-alert.json"]})

    def test_apply_keeps_the_live_tile_ids_of_a_generated_dashboard(self):
        Fake.dashboards = [{"id": "d1", "name": "made", "tags": ["generated"], "tiles": [tile("live-1", "errors")]}]
        path = os.path.join(self.root, "made.json")
        with open(path, "w") as f:
            json.dump({"name": "made", "tags": ["generated"], "tiles": [tile("file-1", "errors"), tile("file-2", "new")]}, f)
        self.sync("apply", "prod", path)
        self.assertEqual([t["id"] for t in Fake.puts[0]["tiles"]], ["live-1", "file-2"])

    def test_a_refused_alert_fails_the_run_and_the_rest_is_still_sent(self):
        self.alert_files("a", "b", "c", "d")
        Fake.alerts = [{"id": "1", "name": "a"}, {"id": "2", "name": "b"}]
        Fake.refused = {"PUT a", "POST c"}
        done = self.sync("apply", "prod", check=False)
        self.assertNotEqual(done.returncode, 0, done.stdout)
        self.assertEqual([p["name"] for p in Fake.puts], ["a", "b"])
        self.assertEqual([p["name"] for p in Fake.posts], ["c", "d"])
        self.assertIn("✗ a: update failed", done.stdout)
        self.assertIn("✗ c: create failed", done.stdout)
        self.assertNotIn("✓ updated a ", done.stdout)
        self.assertNotIn("✓ created c ", done.stdout)

    def test_a_rate_limited_write_is_sent_again(self):
        self.alert_files("a", "b")
        Fake.alerts = [{"id": "1", "name": "a"}]
        Fake.throttled = {"PUT a", "POST b"}
        done = self.sync("apply", "prod")
        self.assertEqual([p["name"] for p in Fake.puts], ["a", "a"])
        self.assertEqual([p["name"] for p in Fake.posts], ["b", "b"])
        self.assertNotIn("✗", done.stdout)

    def test_a_write_the_server_fails_is_sent_again(self):
        self.alert_files("a")
        Fake.alerts = [{"id": "1", "name": "a"}]
        Fake.unavailable = {"PUT a"}
        done = self.sync("apply", "prod")
        self.assertEqual([p["name"] for p in Fake.puts], ["a", "a"])
        self.assertNotIn("✗", done.stdout)

    def test_a_list_that_fails_to_load_sends_nothing(self):
        self.alert_files("a")
        for kind in ("dashboards", "saved-searches", "webhooks", "alerts"):
            Fake.refused = {f"GET {kind}"}
            done = self.sync("apply", "prod", check=False)
            self.assertNotEqual(done.returncode, 0, kind)
            self.assertEqual((Fake.puts, Fake.posts), ([], []), kind)

    def test_responses_larger_than_one_env_value_still_apply_and_export(self):
        # above macOS's whole argument space as well as Linux's 128 KiB a value
        padding = "x" * 2_000_000
        Fake.dashboards = [{"id": "d1", "name": "made", "tags": ["generated"], "tiles": [tile("live-1", "errors")],
                            "savedQuery": padding}]
        self.alert_files("a")
        Fake.alerts = [{"id": "1", "name": "a", "note": padding}]
        path = os.path.join(self.root, "made.json")
        with open(path, "w") as f:
            json.dump({"name": "made", "tags": ["generated"], "tiles": [tile("file-1", "errors")]}, f)
        self.sync("apply", "prod", path)
        self.sync("apply", "prod")
        self.sync("export", "prod")
        self.assertEqual([t["id"] for t in Fake.puts[0]["tiles"]], ["live-1"])
        self.assertEqual(Fake.puts[-1]["name"], "a")

    def test_delete_removes_the_one_object_with_that_exact_name(self):
        Fake.alerts = [{"id": "a1", "name": "errors >= 5 (15m)"}, {"id": "a2", "name": "errors >= 5 (15m) more"}]
        done = self.sync("delete", "prod", "alert", "errors >= 5 (15m)")
        self.assertEqual(Fake.deletes, ["/api/api/v2/alerts/a1"])
        self.assertEqual(json.loads(done.stdout), Fake.alerts[0])

    def test_the_key_never_reaches_curls_command_line(self):
        shim = os.path.join(self.root, "curl")
        with open(shim, "w") as f:
            f.write(f'#!/bin/sh\necho "$@" >>"$0.argv"\nexec {shutil.which("curl")} "$@"\n')
        os.chmod(shim, 0o755)
        self.path_prefix = self.root
        self.alert_files("a", "b")
        Fake.alerts = [{"id": "1", "name": "a"}]
        self.sync("apply", "prod", key="secret-key")
        self.sync("export", "prod", key="secret-key")
        self.sync("delete", "prod", "alert", "a", key="secret-key")
        with open(shim + ".argv") as f:
            argv = f.read()
        self.assertIn("/api/v2/alerts", argv)
        self.assertNotIn("secret-key", argv)
        self.assertEqual(set(Fake.auth), {"Bearer secret-key"})

    def test_delete_refuses_zero_and_two_matches(self):
        Fake.webhooks = [{"id": "w1", "name": "twice"}, {"id": "w2", "name": "twice"}]
        for name in ("missing", "twice"):
            done = self.sync("delete", "prod", "webhook", name, check=False)
            self.assertEqual((done.returncode, done.stdout), (2, ""), done.stderr)
        self.assertEqual(Fake.deletes, [])


if __name__ == "__main__":
    unittest.main()
