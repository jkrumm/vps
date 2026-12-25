"""Tests of scripts/gh-actions-telemetry.py through its two ports: a fake GitHub and a recording OTLP sink."""

import contextlib
import email.message
import importlib.util
import io
import os
import unittest
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("ghat", os.path.join(HERE, "gh-actions-telemetry.py"))
ghat = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ghat)

NOW = ghat.epoch("2026-11-17T20:00:00Z")
CFG = {"owner": "jkrumm", "lookback_hours": 24, "version": "abc1234"}


def run(run_id, status="completed", conclusion="success", updated="2026-11-17T19:25:23Z", name="ci", attempt=1, started="2026-11-17T19:23:08Z"):
    return {
        "id": run_id,
        "name": name,
        "status": status,
        "conclusion": conclusion if status == "completed" else None,
        "event": "push",
        "head_branch": "master",
        "head_sha": "deadbeef",
        "run_attempt": attempt,
        "created_at": "2026-11-17T19:23:08Z",
        "run_started_at": started,
        "updated_at": updated,
        "html_url": f"https://github.com/jkrumm/rb/actions/runs/{run_id}",
    }


def job(job_id, labels=("self-hosted", "vps"), runner="vps-rb", status="completed", conclusion="success"):
    return {
        "id": job_id,
        "name": "check",
        "workflow_name": "ci",
        "status": status,
        "conclusion": conclusion if status == "completed" else None,
        "created_at": "2026-11-17T19:23:09Z",
        "started_at": "2026-11-17T19:23:19Z",
        "completed_at": "2026-11-17T19:25:22Z" if status == "completed" else None,
        "labels": list(labels),
        "runner_id": 22,
        "runner_name": runner,
        "html_url": f"https://github.com/jkrumm/rb/actions/runs/1/job/{job_id}",
    }


class FakeGitHub:
    """GET handler: repos {full_name: runs}, jobs {run_id: [job]}; serves ETags and 304s like the real API."""

    def __init__(self, repos, jobs, attempts=None):
        self.repos, self.jobs, self.calls, self.version = repos, jobs, [], 1
        self.attempts = attempts or {}  # {(run_id, attempt): run} of the attempts the list no longer shows

    def __call__(self, path, etag=None):
        self.calls.append(path)
        if path.startswith("/user/repos"):
            return 200, [{"full_name": n, "archived": False, "owner": {"login": "jkrumm"}} for n in self.repos], None
        if "/actions/runs?" in path:
            repo = path.split("/repos/")[1].split("/actions")[0]
            if repo == "jkrumm/broken":
                raise urllib.error.HTTPError(path, 404, "not found", {}, None)
            tag = f'W/"{repo}-{self.version}"'
            if etag == tag:
                return 304, None, etag
            runs = self.repos[repo]
            return 200, {"total_count": len(runs), "workflow_runs": runs}, tag
        if "/jobs" in path:
            run_id = int(path.split("/runs/")[1].split("/")[0])
            return 200, {"jobs": self.jobs.get(run_id, [])}, None
        if "/attempts/" in path:
            run_id, attempt = path.split("/runs/")[1].split("/attempts/")
            return 200, self.attempts[(int(run_id), int(attempt))], None
        raise AssertionError(path)


class Sink:
    def __init__(self):
        self.sent = []

    def __call__(self, signal, payload):
        self.sent.append((signal, payload))

    def spans(self):
        return [s for sig, p in self.sent if sig == "traces" for s in p["resourceSpans"][0]["scopeSpans"][0]["spans"]]

    def gauges(self):
        out = {}
        for sig, p in self.sent:
            if sig == "metrics":
                for m in p["resourceMetrics"][0]["scopeMetrics"][0]["metrics"]:
                    out[m["name"]] = m["gauge"]["dataPoints"]
        return out


def attr(span_or_point, key):
    for kv in span_or_point["attributes"]:
        if kv["key"] == key:
            return next(iter(kv["value"].values()))
    return None


class RunSpans(unittest.TestCase):
    def test_run_job_and_queue_spans_share_one_trace(self):
        spans = ghat.run_spans("jkrumm/rb", run(1), [job(11)])
        self.assertEqual([attr(s, "ci.kind") for s in spans], ["run", "job", "queue"])
        self.assertEqual(len({s["traceId"] for s in spans}), 1)
        run_span, job_span, queue_span = spans
        self.assertEqual(job_span["parentSpanId"], run_span["spanId"])
        self.assertEqual(queue_span["parentSpanId"], run_span["spanId"])
        # queue: created 19:23:09 -> started 19:23:19 = 10 s; job: 19:23:19 -> 19:25:22 = 123 s
        self.assertEqual(int(queue_span["endTimeUnixNano"]) - int(queue_span["startTimeUnixNano"]), 10_000_000_000)
        self.assertEqual(int(job_span["endTimeUnixNano"]) - int(job_span["startTimeUnixNano"]), 123_000_000_000)
        self.assertEqual(attr(job_span, "ci.runner"), "vps-rb")
        self.assertEqual(attr(job_span, "ci.runner.kind"), "self-hosted")
        self.assertEqual(attr(run_span, "vcs.repository.name"), "rb")
        self.assertEqual(attr(run_span, "cicd.pipeline.result"), "success")

    def test_ids_are_deterministic(self):
        a = ghat.run_spans("jkrumm/rb", run(1), [job(11)])
        b = ghat.run_spans("jkrumm/rb", run(1), [job(11)])
        self.assertEqual([(s["traceId"], s["spanId"]) for s in a], [(s["traceId"], s["spanId"]) for s in b])
        self.assertNotEqual(a[0]["traceId"], ghat.run_spans("jkrumm/rb", run(1, attempt=2), [job(11)])[0]["traceId"])

    def test_failure_is_an_error_span_and_hosted_runners_collapse_to_one_name(self):
        spans = ghat.run_spans("jkrumm/vps", run(2, conclusion="failure"), [job(21, ("ubuntu-latest",), "GitHub Actions 1000012345", conclusion="failure")])
        self.assertEqual(spans[0]["status"]["code"], ghat.SPAN_ERROR)
        self.assertEqual(attr(spans[1], "ci.runner"), "github-hosted")
        self.assertEqual(attr(spans[1], "ci.runner.kind"), "hosted")
        self.assertEqual(attr(spans[1], "cicd.worker.name"), "GitHub Actions 1000012345")

    def test_a_skipped_job_has_no_spans(self):
        spans = ghat.run_spans("jkrumm/rb", run(3, conclusion="cancelled"), [{**job(31), "conclusion": "skipped"}])
        self.assertEqual([attr(s, "ci.kind") for s in spans], ["run"])
        self.assertEqual(attr(spans[0], "cicd.pipeline.result"), "cancellation")

    def test_a_cancelled_job_no_runner_took_is_all_queue(self):
        # GitHub's shape: started_at = created_at, completed_at = the cancel, runner_name "" and runner_id 0
        never_ran = {
            **job(32, ("ubuntu-latest",), "", conclusion="cancelled"),
            "runner_id": 0,
            "started_at": "2026-11-17T19:23:09Z",
        }
        spans = ghat.run_spans("jkrumm/rb", run(3, conclusion="cancelled"), [never_ran])
        self.assertEqual([attr(s, "ci.kind") for s in spans], ["run", "queue"])
        queue = spans[1]
        self.assertEqual(int(queue["endTimeUnixNano"]) - int(queue["startTimeUnixNano"]), 133_000_000_000)

    def test_a_cancelled_job_that_reached_a_runner_keeps_its_job_span(self):
        spans = ghat.run_spans("jkrumm/rb", run(3, conclusion="cancelled"), [job(33, conclusion="cancelled")])
        self.assertEqual([attr(s, "ci.kind") for s in spans], ["run", "job", "queue"])

    def test_a_job_carried_over_into_a_retry_has_no_spans(self):
        # GitHub lists it under a new id, with its first start and end and the retry's created_at
        carried = {**job(34), "created_at": "2026-11-17T19:30:02Z"}
        rerun = {
            **job(35),
            "created_at": "2026-11-17T19:30:02Z",
            "started_at": "2026-11-17T19:30:10Z",
            "completed_at": "2026-11-17T19:31:00Z",
        }
        retry = run(4, attempt=2, started="2026-11-17T19:30:00Z", updated="2026-11-17T19:31:01Z")
        spans = ghat.run_spans("jkrumm/rb", retry, [carried, rerun])
        self.assertEqual([attr(s, "cicd.pipeline.task.run.id") for s in spans], [None, "35", "35"])


class Tick(unittest.TestCase):
    def setUp(self):
        self.gh = FakeGitHub(
            {
                "jkrumm/rb": [run(1), run(2, status="in_progress", updated="2026-11-17T19:59:00Z"), run(3, status="queued", updated="2026-11-17T19:59:30Z")],
                "jkrumm/empty": [],
                "jkrumm/broken": [],
            },
            {1: [job(11)], 2: [job(21, status="in_progress", runner="vps-rb")]},
        )
        self.sink, self.state = Sink(), ghat.new_state()

    def tick(self, now=NOW):
        return ghat.tick(CFG, self.state, self.gh, self.sink, now)

    def test_first_tick_emits_the_completed_run_and_the_gauges(self):
        stats = self.tick()
        self.assertEqual((stats["runs"], stats["spans"]), (1, 3))
        busy = self.sink.gauges()["ci.worker.busy"]
        self.assertEqual([(p["asDouble"], attr(p, "ci.runner.name")) for p in busy], [(1.0, "vps-rb")])
        active = {attr(p, "cicd.pipeline.run.state"): p["asDouble"] for p in self.sink.gauges()["ci.pipeline.run.active"]}
        self.assertEqual(active, {"pending": 1.0, "executing": 1.0})
        self.assertEqual(self.sink.gauges()["ci.poll.repos"][0]["asDouble"], 3.0)

    def test_a_run_is_never_emitted_twice(self):
        self.tick()
        self.gh.version += 1  # the run list changed (new ETag), the completed run is still in it
        stats = self.tick(NOW + 60)
        self.assertEqual(stats["runs"], 0)
        self.assertEqual(len(self.sink.spans()), 3)

    def test_unchanged_repo_costs_a_304_and_keeps_the_gauges(self):
        self.tick()
        self.gh.calls.clear()
        self.tick(NOW + 60)
        list_calls = [c for c in self.gh.calls if "/actions/runs?" in c]
        self.assertIn("/repos/jkrumm/rb/actions/runs?per_page=100", list_calls)
        self.assertEqual(len([c for c in self.gh.calls if "/jobs" in c]), 1)  # only the in-progress run's jobs
        self.assertEqual(self.sink.gauges()["ci.worker.busy"][0]["asDouble"], 1.0)

    def test_an_empty_or_failing_repo_is_looked_at_again_after_ten_minutes_not_every_tick(self):
        self.tick()
        self.gh.calls.clear()
        self.tick(NOW + 60)
        self.assertFalse([c for c in self.gh.calls if "empty" in c or "broken" in c])
        self.gh.calls.clear()
        self.tick(NOW + ghat.EMPTY_RECHECK + 1)
        self.assertTrue([c for c in self.gh.calls if "empty" in c])

    def test_an_empty_repo_keeps_its_etag_so_its_recheck_is_a_304_and_waits_ten_minutes_again(self):
        self.tick()
        self.assertIsNotNone(self.state["repos"]["jkrumm/empty"]["etag"])
        later = NOW + ghat.EMPTY_RECHECK + 1
        self.tick(later)
        self.assertEqual(self.state["repos"]["jkrumm/empty"]["next_check"], later + ghat.EMPTY_RECHECK)

    def test_busy_runner_reads_zero_once_idle_and_a_quiet_repo_gets_one_trailing_zero(self):
        self.tick()
        self.gh.repos["jkrumm/rb"] = [run(1), run(2)]
        self.gh.version += 1
        self.tick(NOW + 60)
        self.assertEqual(self.sink.gauges()["ci.worker.busy"][0]["asDouble"], 0.0)
        self.assertEqual({p["asDouble"] for p in self.sink.gauges()["ci.pipeline.run.active"]}, {0.0})
        self.tick(NOW + 120)
        last = {m["name"] for m in self.sink.sent[-1][1]["resourceMetrics"][0]["scopeMetrics"][0]["metrics"]}
        self.assertNotIn("ci.pipeline.run.active", last)

    def test_runs_older_than_the_lookback_are_not_backfilled(self):
        self.gh.repos["jkrumm/rb"] = [run(1, updated="2026-11-15T19:25:23Z")]
        self.assertEqual(self.tick()["runs"], 0)

    def test_the_per_tick_cap_defers_the_rest_to_the_next_tick(self):
        runs = [run(100 + i, updated=f"2026-11-17T18:{i % 60:02d}:00Z") for i in range(ghat.MAX_RUNS_PER_TICK + 5)]
        self.gh.repos["jkrumm/rb"] = runs
        self.assertEqual(self.tick()["runs"], ghat.MAX_RUNS_PER_TICK)
        self.assertEqual(self.tick(NOW + 60)["runs"], 5)  # same ETag, but the cap dropped it

    def test_a_failed_post_leaves_the_run_unemitted_for_the_next_tick(self):
        def broken(signal, payload):
            raise urllib.error.URLError("clickstack down")

        with self.assertRaises(urllib.error.URLError):
            ghat.tick(CFG, self.state, self.gh, broken, NOW)
        self.assertEqual(self.state["emitted"], {})
        self.assertEqual(self.tick(NOW + 60)["runs"], 1)

    def test_a_jobs_failure_retries_then_emits_the_run_alone(self):
        original = self.gh.__call__

        def flaky(path, etag=None):
            if "/runs/1/attempts" in path:
                raise urllib.error.HTTPError(path, 500, "boom", {}, None)
            return original(path, etag)

        for i in range(ghat.MAX_JOB_TRIES - 1):
            self.assertEqual(ghat.tick(CFG, self.state, flaky, self.sink, NOW + i)["runs"], 0)
        self.assertEqual(ghat.tick(CFG, self.state, flaky, self.sink, NOW + 10)["spans"], 1)


class MissedAttempt(unittest.TestCase):
    """A run re-run before a tick read its first attempt: the list shows attempt 2 only."""

    FIRST = "/repos/jkrumm/rb/actions/runs/1/attempts/1"

    def setUp(self):
        self.retry = run(1, attempt=2, started="2026-11-17T19:30:00Z", updated="2026-11-17T19:31:01Z")
        self.first = run(1, conclusion="failure")
        self.gh = FakeGitHub({"jkrumm/rb": [self.retry]}, {1: []}, {(1, 1): self.first})
        self.sink, self.state = Sink(), ghat.new_state()

    def tick(self, gh=None, now=NOW):
        return ghat.tick(CFG, self.state, gh or self.gh, self.sink, now)

    def results(self):
        return [(attr(s, "ci.run.attempt"), attr(s, "cicd.pipeline.result")) for s in self.sink.spans()]

    def test_the_first_attempt_is_fetched_and_sent_once(self):
        self.assertEqual(self.tick()["runs"], 2)
        self.assertEqual(self.results(), [("1", "failure"), ("2", "success")])
        self.gh.version += 1
        self.gh.calls.clear()
        self.assertEqual(self.tick(now=NOW + 60)["runs"], 0)
        self.assertNotIn(self.FIRST, self.gh.calls)

    def test_a_first_attempt_older_than_the_lookback_is_noted_and_not_sent(self):
        self.gh.attempts[(1, 1)] = run(1, updated="2026-11-15T19:25:23Z")
        self.assertEqual(self.tick()["runs"], 1)
        self.assertIn("jkrumm/rb#1#1", self.state["emitted"])

    def test_a_failed_attempt_fetch_keeps_the_etag_so_the_next_tick_reads_again(self):
        def flaky(path, etag=None):
            if path == self.FIRST:
                raise urllib.error.HTTPError(path, 500, "boom", {}, None)
            return self.gh(path, etag)

        self.assertEqual(self.tick(flaky)["runs"], 1)
        self.assertIsNone(self.state["repos"]["jkrumm/rb"]["etag"])
        self.assertEqual(self.tick(now=NOW + 60)["runs"], 1)
        self.assertEqual(self.results(), [("2", "success"), ("1", "failure")])


class Stalling(FakeGitHub):
    """Reading the answer of every call whose path holds `stall` times out."""

    stall = "/repos/jkrumm/slow/"

    def __call__(self, path, etag=None):
        if self.stall in path:
            raise TimeoutError("The read operation timed out")
        return super().__call__(path, etag)


class ReadTimeout(unittest.TestCase):
    def test_a_read_timeout_on_one_repo_warns_and_the_tick_goes_on(self):
        gh = Stalling({"jkrumm/rb": [run(1)], "jkrumm/slow": [run(2)]}, {1: [job(11)]})
        sink = Sink()
        stats = ghat.tick(CFG, ghat.new_state(), gh, sink, NOW)
        self.assertEqual((stats["errors"], stats["runs"]), (1, 1))
        self.assertIn("ci.poll.repos", sink.gauges())

    def test_a_failure_that_ends_the_tick_names_its_call(self):
        gh = Stalling({}, {})
        gh.stall = "/user/repos"
        err = io.StringIO()
        with contextlib.redirect_stderr(err), self.assertRaises(TimeoutError):
            ghat.tick(CFG, ghat.new_state(), gh, Sink(), NOW)
        self.assertEqual(err.getvalue(), "warn: repo list failed\n")


class JobsReadTimeout(unittest.TestCase):
    def test_a_timed_out_live_jobs_call_leaves_the_runner_out_of_the_busy_gauge(self):
        running = [run(2, status="in_progress")]
        gh = Stalling({"jkrumm/rb": running}, {2: [job(22, status="in_progress")]})
        gh.stall = "/attempts/"
        state = ghat.new_state()
        state["runners"]["vps-rb"] = {"repo": "jkrumm/rb", "seen": NOW}
        sink = Sink()
        ghat.tick(CFG, state, gh, sink, NOW)
        self.assertNotIn("ci.worker.busy", sink.gauges())
        self.assertIn("ci.pipeline.run.active", sink.gauges())


class Spent(FakeGitHub):
    """Every call is refused while `down` is set, as a spent quota refuses them."""

    down = False

    def __call__(self, path, etag=None):
        if self.down:
            raise ghat.RateLimited("GitHub rate limit", NOW + 600)
        return super().__call__(path, etag)


class RateLimit(unittest.TestCase):
    def setUp(self):
        self.gh = Spent({"jkrumm/rb": [run(1)]}, {1: [job(11)]})
        self.sink, self.state = Sink(), ghat.new_state()

    def wait(self, now):
        return ghat.tick_or_wait(CFG, self.state, self.gh, self.sink, now)

    def test_a_spent_quota_is_a_wait_until_the_reset_and_the_run_is_read_after_it(self):
        self.gh.down = True
        self.assertEqual(self.wait(NOW), {"waiting_s": 600})
        self.assertEqual(self.state["rate_limited_until"], NOW + 600)
        self.assertEqual(self.sink.sent, [])
        self.gh.down, self.gh.calls = False, []
        self.assertEqual(self.wait(NOW + 60), {"waiting_s": 540})
        self.assertEqual(self.gh.calls, [])  # no call while it waits
        stats = self.wait(NOW + 601)
        self.assertEqual(stats["runs"], 1)
        self.assertEqual(len(self.sink.spans()), 3)  # the run, its job, its queue
        self.assertNotIn("rate_limited_until", self.state)

    def test_the_wait_comes_from_retry_after_then_the_reset_header_then_a_fallback(self):
        self.assertEqual(ghat.rate_limit_until({"retry-after": "120", "x-ratelimit-reset": "9999"}, NOW), NOW + 120)
        self.assertEqual(ghat.rate_limit_until({"x-ratelimit-reset": "1796004680"}, NOW), 1796004680)
        self.assertEqual(ghat.rate_limit_until({}, NOW), NOW + ghat.RATE_LIMIT_FALLBACK)


class QuotaHeaders(unittest.TestCase):
    def test_a_403_with_an_exhausted_quota_raises_rate_limited_until_its_reset(self):
        headers = email.message.Message()
        headers["x-ratelimit-remaining"] = "0"
        headers["x-ratelimit-reset"] = str(int(NOW + 900))
        refusal = urllib.error.HTTPError("https://api.github.com/x", 403, "Forbidden", headers, None)

        def refuse(*args, **kwargs):
            raise refusal

        original, urllib.request.urlopen = urllib.request.urlopen, refuse
        try:
            with self.assertRaises(ghat.RateLimited) as caught:
                ghat.make_gh("token")("/repos/jkrumm/rb/actions/runs")
        finally:
            urllib.request.urlopen = original
        self.assertEqual(caught.exception.until, NOW + 900)


if __name__ == "__main__":
    unittest.main()
