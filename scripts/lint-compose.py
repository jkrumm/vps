#!/usr/bin/env python3
"""Lint the compose files against the AGENTS.md invariants (Security Invariants, RollHook constraints).

Parses the YAML directly (PyYAML, no Docker), so no secrets or env are needed and ${VAR} references
stay visible as written. Exit 1 with file:service messages on any violation.
"""
import glob
import re
import sys

import yaml

# AGENTS.md → Security Invariants: only these (file, service) pairs may publish ports.
# The Tailscale/loopback bind is still enforced unless the pair is in PUBLIC_PORTS.
ALLOWED_PORTS = {
    ("compose.networking.yml", "traefik"),
    ("compose.monitoring.yml", "clickstack"),  # 13133 OTel health, 8123 ClickHouse HTTP
    ("compose.monitoring.yml", "dozzle"),
    ("apps/fpp/compose.yml", "mariadb"),
}
# The one documented public exception: FPP MariaDB TCP 33306.
PUBLIC_PORTS = {("apps/fpp/compose.yml", "mariadb")}

TAILSCALE_BIND = re.compile(r"^(\$\{VPS_TAILSCALE_IP:\?[^}]*\}|\$\{VPS_TAILSCALE_IP:-127\.0\.0\.1\}|127\.0\.0\.1):")
STATEFUL_IMAGE = re.compile(r"(^|/)(postgres|valkey|redis|mariadb|mysql|clickhouse|clickstack)", re.I)
# Docker-API plumbing: a recreate drops Traefik's provider / strands Watchtower itself.
PLUMBING_IMAGE = re.compile(r"(^|/)docker-socket-proxy", re.I)
WATCHTOWER_LABEL = "com.centurylinklabs.watchtower.enable"


def labels_of(svc):
    labels = svc.get("labels") or {}
    if isinstance(labels, list):
        return dict(item.split("=", 1) if "=" in item else (item, "") for item in labels)
    return {k: str(v) for k, v in labels.items()}


def image_tag(image):
    last = image.rsplit("/", 1)[-1]
    return last.split(":", 1)[1] if ":" in last else "latest"


def lint_service(path, name, svc):
    """Return a list of violation messages for one service dict."""
    where = f"{path}:{name}"
    errors = []
    image = svc.get("image", "")
    ports = svc.get("ports") or []
    rollhook = "${IMAGE_TAG" in image

    if ports and (path, name) not in ALLOWED_PORTS:
        errors.append(f"{where}: publishes ports {ports} but is not in the ports allowlist")
    if ports and (path, name) not in PUBLIC_PORTS:
        for port in ports:
            if not isinstance(port, str) or not TAILSCALE_BIND.match(port):
                errors.append(f"{where}: port {port!r} must bind ${{VPS_TAILSCALE_IP:?...}} or 127.0.0.1")

    if (path, name) == INGEST_SERVICE and labels_of(svc).get(INGEST_UNTRACED_LABEL) != "false":
        errors.append(f"{where}: needs label {INGEST_UNTRACED_LABEL}=false (telemetry ingest is not traced)")

    if rollhook:
        if ports:
            errors.append(f"{where}: RollHook app must not publish ports")
        if "container_name" in svc:
            errors.append(f"{where}: RollHook app must not set container_name")
        if "healthcheck" not in svc:
            errors.append(f"{where}: RollHook app needs a healthcheck")

    if STATEFUL_IMAGE.search(image):
        if labels_of(svc).get(WATCHTOWER_LABEL) != "false":
            errors.append(f"{where}: stateful service needs label {WATCHTOWER_LABEL}=false")
        if image_tag(image) == "latest":
            errors.append(f"{where}: stateful service must pin an image tag, not :latest ({image})")
    if PLUMBING_IMAGE.search(image):
        if labels_of(svc).get(WATCHTOWER_LABEL) != "false":
            errors.append(f"{where}: socket proxy needs label {WATCHTOWER_LABEL}=false (a Watchtower recreate drops Traefik's docker provider)")
        if image_tag(image) == "latest":
            errors.append(f"{where}: socket proxy must pin an image tag, not :latest ({image})")
    return errors


def lint_compose(path, config):
    errors = []
    for name, svc in (config.get("services") or {}).items():
        errors += lint_service(path, name, svc)
    return errors


# clickstack/otel-custom.yaml: the internal-tier pipelines that must scrub client addresses before storage.
SCRUB_PIPELINES = ("traces/internal", "logs/in-internal")


def lint_collector(path, config):
    errors = []
    pipelines = (config.get("service") or {}).get("pipelines") or {}
    for name in SCRUB_PIPELINES:
        if "transform/scrub" not in (pipelines.get(name) or {}).get("processors", []):
            errors.append(f"{path}:{name}: pipeline must run transform/scrub (no client address is stored)")
    scrub = (config.get("processors") or {}).get("transform/scrub") or {}
    if scrub.get("error_mode") != "propagate":
        errors.append(f"{path}:transform/scrub: error_mode must be propagate (ignore stores the record unredacted)")
    return errors


# traefik/traefik.yml samples every request (the sampler is parent-based, so a lower rate also drops the backends'
# spans); the OTLP ingest router alone opts out, on its own router label.
INGEST_SERVICE = ("compose.monitoring.yml", "clickstack")
INGEST_UNTRACED_LABEL = "traefik.http.routers.clickstack-otel.observability.tracing"


def lint_traefik(path, config):
    rate = (config.get("tracing") or {}).get("sampleRate", 1)
    if rate < 1:
        return [f"{path}:tracing.sampleRate: {rate} samples the edge; remove it (every request is traced)"]
    return []


# Dev rehearses a ClickStack bump: its default tag is prod's, CLICKSTACK_TAG overrides it.
DEV_CLICKSTACK_IMAGE = re.compile(r"^clickhouse/clickstack-all-in-one:\$\{CLICKSTACK_TAG:-([^}]+)\}$")


def lint_dev_tag(dev, monitoring):
    prod = image_tag(monitoring["services"]["clickstack"]["image"])
    image = dev["services"]["clickstack"]["image"]
    match = DEV_CLICKSTACK_IMAGE.match(image)
    if not match or match.group(1) != prod:
        return [f"compose.dev.yml:clickstack: image must default to the prod tag, ${{CLICKSTACK_TAG:-{prod}}} (is {image})"]
    return []


# Crontab turns an unescaped % into a newline: the command is cut there and the job does nothing.
CRON_ASSIGNMENT = re.compile(r"^\s*[A-Za-z_]\w*\s*=")
# `op inject` reads a reference wherever it stands, a comment included, and fails on one it cannot resolve.
# The root templates are read by `op run` alone and keep theirs.
INJECTED_TEMPLATES = ("apps/*/.env.tpl", "apps/shutterflow/key-broker.env.tpl", "cron/*.env.tpl")


def lint_cron(path, text):
    return [f"{path}:{number}: unescaped % ends the cron command here (write \\%)"
            for number, line in enumerate(text.splitlines(), 1)
            if not line.lstrip().startswith("#") and not CRON_ASSIGNMENT.match(line) and re.search(r"(?<!\\)%", line)]


def lint_template(path, text):
    return [f"{path}:{number}: comment holds an op reference, which `op inject` reads (drop the scheme)"
            for number, line in enumerate(text.splitlines(), 1)
            if line.lstrip().startswith("#") and "op://" in line]


def lint_text_files():
    cron = [p for p in glob.glob("cron/*") if not p.endswith(".env.tpl")]
    templates = [p for pattern in INJECTED_TEMPLATES for p in glob.glob(pattern)]
    errors = []
    for paths, lint in ((cron, lint_cron), (templates, lint_template)):
        for path in sorted(paths):
            with open(path) as f:
                errors += lint(path, f.read())
    return errors


def load_compose(path):
    with open(path) as f:
        config = yaml.safe_load(f)
    if not isinstance(config, dict):
        raise RuntimeError(f"{path}: not a YAML mapping")
    return config


def main():
    files = sorted(glob.glob("compose.networking.yml") + glob.glob("compose.infra.yml")
                   + glob.glob("compose.monitoring.yml") + glob.glob("apps/*/compose.yml"))
    errors = []
    for path in files:
        errors += lint_compose(path, load_compose(path))
    collector = "clickstack/otel-custom.yaml"
    errors += lint_collector(collector, load_compose(collector))
    traefik = "traefik/traefik.yml"
    errors += lint_traefik(traefik, load_compose(traefik))
    # Traefik hot-reloads these and keeps the old config when one does not parse: a broken file is silent in prod.
    for path in sorted(glob.glob("traefik/dynamic/*")):
        load_compose(path)
    errors += lint_text_files()
    # The dev stack mirrors prod and is not held to the prod invariants: syntax, and the ClickStack tag.
    errors += lint_dev_tag(load_compose("compose.dev.yml"), load_compose("compose.monitoring.yml"))
    for line in errors:
        print(f"✗ {line}", file=sys.stderr)
    if errors:
        return 1
    print(f"OK: compose invariants hold across {len(files)} files")
    return 0


if __name__ == "__main__":
    sys.exit(main())
