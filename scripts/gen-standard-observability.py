#!/usr/bin/env python3
"""Generate the standard dashboard and alerts of every registry entry marked `standard: <name>`.

observability/services.yaml (the registry) + observability/templates/<name>.json -> one dashboard file
and two alert files per marked, active service. The files are committed; HyperDX gets them through
`make hyperdx-apply`. Contract: docs/observability.md -> "Standard defaults".

  (no flag)   write the files, and remove generated files whose entry is no longer marked
  --check     write nothing; exit 1 when a committed file differs from what would be written
  --routes    print the door-route command of every generated alert (owner-only to run)

Every generated file carries the tag `generated`: that is how a stale one is found, and why
`make hyperdx-export` leaves it alone. A hand-written file is never overwritten.
Exit 2: the registry or a target file is in the way (nothing is written).
"""

import argparse
import glob
import hashlib
import json
import os
import re
import sys

import yaml

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REGISTRY = os.path.join(ROOT, "observability", "services.yaml")
TEMPLATES = os.path.join(ROOT, "observability", "templates")
OUT = os.path.join(ROOT, "observability")

STANDARDS = ("basalt-server",)
# The error burst (the errors tile and its alert). `all` (the default) counts every error span, outbound client spans
# included. `inbound` leaves the client spans out, so a failure in a third-party call the service makes does not count;
# its server spans and jobs still do. It counts traces, not spans: one failed job run marks several nested spans.
# Value: (WHERE condition, aggregation, its value expression, the tile's words, the alert note's words).
ERROR_SCOPES = {
    "all": ("(StatusCode = 'Error' OR (SpanKind = 'Server' AND SpanAttributes['http.response.status_code'] >= '500'))",
            "count", "", "error spans or 5xx", "error spans or 5xx"),
    "inbound": ("SpanKind != 'Client' AND (StatusCode = 'Error' OR (SpanKind = 'Server' AND SpanAttributes['http.response.status_code'] >= '500'))",
                "count_distinct", "TraceId", "failed traces",
                "failed traces (traces with an inbound error span or 5xx; outbound client calls left out)"),
}
GENERATED_TAG = "generated"
KINDS = ("dashboards", "alerts")
# `logs`: the service records each server fault as an ERROR/FATAL log, so the tile and the alert count logs, plus the
# log events named in the entry's `error_events`.
LOGS_SCOPE = "logs"
# HyperDX alert intervals.
WINDOWS = {
    "1m": "1 minute",
    "5m": "5 minutes",
    "15m": "15 minutes",
    "30m": "30 minutes",
    "1h": "1 hour",
    "6h": "6 hours",
    "12h": "12 hours",
    "1d": "1 day",
}
EVENT = re.compile(r"^[a-z0-9_]+(\.[a-z0-9_]+)*$")
# The values land inside SQL string literals and file names.
SAFE = re.compile(r"^[a-z0-9]+(-[a-z0-9]+)*$")


class Refused(Exception):
    """The registry or the output directory does not allow generating."""


def slugify(name):
    """The file name hyperdx-sync.sh gives a dashboard or alert of this name."""
    return re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")


def render(value):
    """The bytes of a file, in the form `hyperdx-sync.sh export` writes."""
    return json.dumps(value, indent=2, sort_keys=True) + "\n"


def marked_entries(registry_path):
    with open(registry_path, encoding="utf-8") as f:
        doc = yaml.safe_load(f)
    entries = []
    for entry in doc.get("services", []):
        if "standard" not in entry or entry.get("status") == "retired":
            continue
        name = entry.get("name")
        if entry["standard"] not in STANDARDS:
            raise Refused(f"{name}: unknown standard {entry['standard']!r} (known: {', '.join(STANDARDS)})")
        for key in ("name", "namespace", "repo", "env"):
            if not SAFE.match(str(entry.get(key, ""))):
                raise Refused(f"{name}: {key} {entry.get(key)!r} must be lowercase words joined by '-'")
        check_error_fields(entry)
        entries.append(entry)
    return sorted(entries, key=lambda e: e["name"])


def check_error_fields(entry):
    """The optional fields that shape the error alert."""
    name = entry.get("name")
    scope = entry.get("error_scope", "all")
    scopes = (*ERROR_SCOPES, LOGS_SCOPE)
    if scope not in scopes:
        raise Refused(f"{name}: error_scope {scope!r} must be one of: {', '.join(scopes)}")
    threshold = entry.get("error_threshold", 3)
    if type(threshold) is not int or threshold < 1:
        raise Refused(f"{name}: error_threshold {threshold!r} must be a whole number of 1 or more")
    window = entry.get("error_window", "15m")
    if window not in WINDOWS:
        raise Refused(f"{name}: error_window {window!r} must be one of: {', '.join(WINDOWS)}")
    events = entry.get("error_events", [])
    if events and scope != LOGS_SCOPE:
        raise Refused(f"{name}: error_events needs error_scope: {LOGS_SCOPE}")
    if not isinstance(events, list) or not all(EVENT.match(str(e)) for e in events):
        raise Refused(f"{name}: error_events {events!r} must be a list of event names")


def error_words(entry):
    """The template words of the error tile and its alert."""
    scope = entry.get("error_scope", "all")
    words = {
        "__ERROR_THRESHOLD__": entry.get("error_threshold", 3),
        "__ERROR_WINDOW__": entry.get("error_window", "15m"),
        "__ERROR_PERIOD__": WINDOWS[entry.get("error_window", "15m")],
    }
    if scope != LOGS_SCOPE:
        where, agg, value, tile, text = ERROR_SCOPES[scope]
        return words | {
            "__ERROR_SOURCE__": "Traces",
            "__ERROR_TILE__": tile,
            "__ERROR_AGG__": agg,
            "__ERROR_VALUE__": value,
            "__ERROR_WHERE__": where,
            "__ERROR_TEXT__": text,
        }
    events = entry.get("error_events", [])
    where = "SeverityNumber >= 17"
    if events:
        names = ", ".join(f"'{e}'" for e in events)
        where = f"({where} OR LogAttributes['event.name'] IN ({names}))"
    also = "".join(f" or {e}" for e in events)
    return words | {
        "__ERROR_SOURCE__": "Logs",
        "__ERROR_AGG__": "count",
        "__ERROR_VALUE__": "",
        "__ERROR_TILE__": f"error logs{also}",
        "__ERROR_WHERE__": where,
        "__ERROR_TEXT__": f"error logs{also}",
    }


def substitute(value, words):
    if isinstance(value, str):
        # A word that is the whole value keeps its type: a threshold stays a number.
        if value in words:
            return words[value]
        for token, word in words.items():
            value = value.replace(token, str(word))
        return value
    if isinstance(value, list):
        return [substitute(v, words) for v in value]
    if isinstance(value, dict):
        return {k: substitute(v, words) for k, v in value.items()}
    return value


def documents(entry):
    """(kind, document) of one entry: its dashboard and its alerts."""
    with open(os.path.join(TEMPLATES, entry["standard"] + ".json"), encoding="utf-8") as f:
        template = json.load(f)
    words = {
        "__SERVICE__": entry["name"],
        "__NAMESPACE__": entry["namespace"],
        "__REPO__": entry["repo"],
        "__ENV__": entry["env"],
        **error_words(entry),
    }
    doc = substitute(template, words)
    for tile in doc["dashboard"]["tiles"]:
        # The template names a tile by a short key; HyperDX wants a 24 hex id, stable across runs.
        tile["id"] = hashlib.sha256(f"{entry['name']}/{tile['id']}".encode()).hexdigest()[:24]
    return [("dashboards", doc["dashboard"])] + [("alerts", alert) for alert in doc["alerts"]]


def expected_files(registry_path):
    """{relative path: document} for every marked entry."""
    files = {}
    for entry in marked_entries(registry_path):
        for kind, doc in documents(entry):
            files[os.path.join(kind, slugify(doc["name"]) + ".json")] = doc
    return files


def existing_files(out):
    """{relative path: document} of what is on disk."""
    found = {}
    for kind in KINDS:
        for path in sorted(glob.glob(os.path.join(out, kind, "*.json"))):
            with open(path, encoding="utf-8") as f:
                found[os.path.join(kind, os.path.basename(path))] = json.load(f)
    return found


def is_generated(doc):
    return GENERATED_TAG in (doc.get("tags") or [])


def refuse_hand_written(expected, existing):
    """A hand-written file under a generated file's path or name stays: the adopting change removes it."""
    names = {(os.path.dirname(path), doc["name"]) for path, doc in expected.items()}
    for path, doc in existing.items():
        if not is_generated(doc) and (path in expected or (os.path.dirname(path), doc.get("name")) in names):
            raise Refused(f"{path} is hand-written and holds a generated name: delete it (and its tile) first")


def differences(expected, out):
    existing = existing_files(out)
    found = []
    for path, doc in sorted(expected.items()):
        target = os.path.join(out, path)
        if not os.path.exists(target):
            found.append(f"missing: {path}")
            continue
        with open(target, "rb") as f:
            if f.read() != render(doc).encode():
                found.append(f"differs: {path}")
    found += [f"stale: {p} (no registry entry produces it)" for p, d in existing.items() if is_generated(d) and p not in expected]
    return found


def generate(expected, out):
    for path, doc in existing_files(out).items():
        if is_generated(doc) and path not in expected:
            os.remove(os.path.join(out, path))
            print(f"removed {path} (delete it in HyperDX too)")
    for path, doc in sorted(expected.items()):
        target = os.path.join(out, path)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "w", encoding="utf-8") as f:
            f.write(render(doc))
        print(f"wrote {path}")


def routes(registry_path):
    lines = []
    for entry in marked_entries(registry_path):
        for kind, doc in documents(entry):
            if kind == "alerts":
                lines.append(f'factory door route-set --source hyperdx --monitor "{doc["name"]}" --repo {entry["repo"]}')
    return lines


def main(argv=None):
    ap = argparse.ArgumentParser(description="Generate the standard dashboards and alerts from the registry.")
    ap.add_argument("--registry", default=REGISTRY)
    ap.add_argument("--out", default=OUT, help="directory holding dashboards/ and alerts/")
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true")
    mode.add_argument("--routes", action="store_true")
    args = ap.parse_args(argv)

    try:
        if args.routes:
            print("\n".join(routes(args.registry)) or "no entry is marked: no routes")
            return 0
        expected = expected_files(args.registry)
        refuse_hand_written(expected, existing_files(args.out))
        if args.check:
            found = differences(expected, args.out)
            for line in found:
                print(line, file=sys.stderr)
            if found:
                print("generated files are not what the generator writes: run `make gen-standard`", file=sys.stderr)
                return 1
            print(f"{len(expected)} generated files up to date")
            return 0
        generate(expected, args.out)
        if not expected:
            print("no entry is marked: nothing to generate")
    except Refused as exc:
        print(f"gen-standard: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
