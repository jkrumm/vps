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
    dashboards, alerts, webhooks, puts, deletes = [], [], [], [], []

    def log_message(self, *args):
        pass

    def reply(self, body):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(json.dumps(body).encode())

    def do_GET(self):
        kind = self.path.rsplit("/", 1)[-1]
        data = {"dashboards": self.dashboards, "alerts": self.alerts, "webhooks": self.webhooks}
        self.reply({"data": data.get(kind, [])})

    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        self.reply({"valid": True})

    def do_PUT(self):
        self.puts.append(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
        self.reply({})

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

    def sync(self, *args, check=True):
        env = dict(os.environ, HYPERDX_PROD_ACCESS_KEY="test", HYPERDX_PROD_BASE_URL=self.base, no_proxy="*")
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

    def test_delete_removes_the_one_object_with_that_exact_name(self):
        Fake.alerts = [{"id": "a1", "name": "errors >= 5 (15m)"}, {"id": "a2", "name": "errors >= 5 (15m) more"}]
        done = self.sync("delete", "prod", "alert", "errors >= 5 (15m)")
        self.assertEqual(Fake.deletes, ["/api/api/v2/alerts/a1"])
        self.assertEqual(json.loads(done.stdout), Fake.alerts[0])

    def test_delete_refuses_zero_and_two_matches(self):
        Fake.webhooks = [{"id": "w1", "name": "twice"}, {"id": "w2", "name": "twice"}]
        for name in ("missing", "twice"):
            done = self.sync("delete", "prod", "webhook", name, check=False)
            self.assertEqual((done.returncode, done.stdout), (2, ""), done.stderr)
        self.assertEqual(Fake.deletes, [])


if __name__ == "__main__":
    unittest.main()
