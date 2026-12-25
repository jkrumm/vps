import importlib.util
import os
import pathlib
import unittest

spec = importlib.util.spec_from_file_location("lint_compose", pathlib.Path(__file__).with_name("lint-compose.py"))
lint = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lint)

HC = {"test": ["CMD", "true"]}
WT = {"com.centurylinklabs.watchtower.enable": "false"}


def run(svc, path="apps/x/compose.yml", name="svc"):
    return lint.lint_service(path, name, svc)


class LintComposeTest(unittest.TestCase):
    def test_clean_rollhook_app(self):
        self.assertEqual(run({"image": "${IMAGE_TAG:-r/x:latest}", "healthcheck": HC}), [])

    def test_unlisted_port_rejected(self):
        errors = run({"image": "nginx:1", "ports": ["8080:80"]})
        self.assertTrue(any("allowlist" in e for e in errors))
        self.assertTrue(all(e.startswith("apps/x/compose.yml:svc:") for e in errors))

    def test_allowlisted_port_must_bind_tailscale(self):
        path, name = "compose.monitoring.yml", "dozzle"
        self.assertEqual(lint.lint_service(path, name, {"image": "d:1", "ports": ["${VPS_TAILSCALE_IP:?must be set}:7007:7007"]}), [])
        self.assertTrue(lint.lint_service(path, name, {"image": "d:1", "ports": ["7007:7007"]}))

    def test_public_mariadb_exception(self):
        svc = {"image": "mariadb:11.4", "ports": ["33306:3306"], "labels": WT}
        self.assertEqual(lint.lint_service("apps/fpp/compose.yml", "mariadb", svc), [])

    def test_rollhook_constraints(self):
        errors = run({"image": "${IMAGE_TAG:-r/x:latest}", "container_name": "x"})
        self.assertEqual(len(errors), 2)

    def test_socket_proxy_needs_label_and_pin(self):
        self.assertEqual(len(run({"image": "tecnativa/docker-socket-proxy:latest"})), 2)
        self.assertEqual(len(run({"image": "tecnativa/docker-socket-proxy"})), 2)
        self.assertEqual(run({"image": "tecnativa/docker-socket-proxy:lts@sha256:abc", "labels": WT}), [])

    def test_stateful_needs_label_and_pin(self):
        self.assertEqual(len(run({"image": "postgres"})), 2)
        self.assertEqual(run({"image": "postgres:18", "labels": [f"{lint.WATCHTOWER_LABEL}=false"]}), [])
        self.assertTrue(run({"image": "valkey/valkey:latest", "labels": WT}))

    def test_dev_clickstack_tag_follows_prod(self):
        def errors(dev_image):
            stack = lambda image: {"services": {"clickstack": {"image": image}}}
            return lint.lint_dev_tag(stack(dev_image), stack("clickhouse/clickstack-all-in-one:2.45.0"))

        self.assertEqual(errors("clickhouse/clickstack-all-in-one:${CLICKSTACK_TAG:-2.45.0}"), [])
        self.assertEqual(len(errors("clickhouse/clickstack-all-in-one:${CLICKSTACK_TAG:-2.49.0}")), 1)
        self.assertEqual(len(errors("clickhouse/clickstack-all-in-one:latest")), 1)

    def test_edge_traces_every_request(self):
        self.assertEqual(lint.lint_traefik("t.yml", {"tracing": {"serviceName": "traefik"}}), [])
        self.assertEqual(lint.lint_traefik("t.yml", {"tracing": {"sampleRate": 1.0}}), [])
        self.assertEqual(len(lint.lint_traefik("t.yml", {"tracing": {"sampleRate": 0.1}})), 1)

    def test_ingest_router_is_not_traced(self):
        def errors(labels):
            return lint.lint_service("compose.monitoring.yml", "clickstack",
                                     {"image": "clickstack:2", "labels": {**WT, **labels}})

        self.assertEqual(errors({lint.INGEST_UNTRACED_LABEL: "false"}), [])
        self.assertEqual(len(errors({})), 1)
        self.assertEqual(len(errors({lint.INGEST_UNTRACED_LABEL: "true"})), 1)

    def test_cron_and_injected_templates_hold_nothing_that_breaks_them(self):
        # The lines of f147cf4 (five Sundays without a run) and cf394cd (a failed inject), before their fixes.
        cron = """PATH=/usr/bin\n# 100% comment\n30 4 * * 0 jkrumm /bin/bash -c 'echo "=== $(date -u +%FT%TZ)"'\n"""
        self.assertEqual(len(lint.lint_cron("cron/x", cron)), 1)
        self.assertEqual(lint.lint_cron("cron/x", cron.replace("%", "\\%")), [])
        template = "# the field to the item first, an op:// ref to a missing field fails the inject.\nX=op://vps/a/b\n"
        self.assertEqual(len(lint.lint_template("apps/x/.env.tpl", template)), 1)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(pathlib.Path(__file__).parent.parent)
        self.assertEqual(lint.lint_text_files(), [])

    def test_internal_pipelines_scrub_client_addresses(self):
        def config(logs_processors, error_mode="propagate"):
            return {"processors": {"transform/scrub": {"error_mode": error_mode}},
                    "service": {"pipelines": {"traces/internal": {"processors": ["transform/scrub", "batch"]},
                                              "logs/in-internal": {"processors": logs_processors}}}}

        self.assertEqual(lint.lint_collector("c.yaml", config(["transform/scrub"])), [])
        self.assertEqual(len(lint.lint_collector("c.yaml", config(["transform/env"]))), 1)
        self.assertEqual(len(lint.lint_collector("c.yaml", config(["transform/scrub"], "ignore"))), 1)


if __name__ == "__main__":
    unittest.main()
