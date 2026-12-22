"""The simulated users of scripts/ha-probe.py: what they retry, and how it is counted."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
from pathlib import Path
import threading
from types import SimpleNamespace
from urllib.parse import urlsplit

import pytest

SCRIPT = Path(__file__).parents[2] / "scripts" / "ha-probe.py"
spec = importlib.util.spec_from_file_location("ha_probe", SCRIPT)
probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(probe)


@pytest.fixture
def server():
    """Answers with the next status of `answers` (the last one repeats) and keeps the headers."""
    state = SimpleNamespace(answers=[201], seen=[])

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            self.rfile.read(int(self.headers["Content-Length"]))
            state.seen.append(self.headers)
            status = state.answers.pop(0) if len(state.answers) > 1 else state.answers[0]
            body = b'{"id": "record-1"}'
            self.send_response(status)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    state.url = urlsplit(f"http://127.0.0.1:{httpd.server_port}")
    yield state
    httpd.shutdown()
    httpd.server_close()


def write(server, retry, stop=None):
    rows = []
    args = SimpleNamespace(host="test", retry=retry)
    result = probe.attempts(args, server.url, stop or threading.Event(), rows.append, 1, "write", 1,
                            201, "POST", "/api/hollows", {"name": "a", "text": "b"},
                            {"Idempotency-Key": "key-1"})
    return result, rows


@pytest.fixture
def no_waiting(monkeypatch):
    monkeypatch.setattr(probe, "wait_before", lambda retry, mode: 0)


def test_backoff_doubles_up_to_the_cap():
    assert [probe.wait_before(n, "backoff") for n in range(1, 7)] == [0.25, 0.5, 1, 2, 4, 4]


def test_jitter_spreads_around_the_same_wait():
    waits = [probe.wait_before(3, "jitter") for _ in range(2000)]
    assert min(waits) >= 0.5 and max(waits) <= 1.5
    assert len(set(waits)) > 1000
    assert sum(waits) / len(waits) == pytest.approx(1, abs=0.05)


def test_a_retried_write_keeps_its_key(server, no_waiting):
    server.answers = [503, 503, 201]
    (ok, _, _), rows = write(server, "jitter")
    assert ok
    assert [(row.attempt, row.status) for row in rows] == [(1, 503), (2, 503), (3, 201)]
    assert [headers["Idempotency-Key"] for headers in server.seen] == ["key-1"] * 3
    assert [row.record_id for row in rows] == ["", "", "record-1"]


def test_retries_end(server, no_waiting):
    server.answers = [503]
    (ok, _, _), rows = write(server, "backoff")
    assert not ok and len(rows) == 1 + probe.RETRIES


@pytest.mark.parametrize("retry, status", [("none", 503), ("jitter", 401), ("jitter", 422)])
def test_no_retry(server, no_waiting, retry, status):
    server.answers = [status]
    assert len(write(server, retry)[1]) == 1


def test_no_answer_is_retried(no_waiting, server):
    server.url = urlsplit("http://127.0.0.1:1")
    assert len(write(server, "jitter")[1]) == 1 + probe.RETRIES


def test_the_end_of_the_run_stops_the_retries(server):
    stop = threading.Event()
    stop.set()
    server.answers = [503]
    assert len(write(server, "jitter", stop)[1]) == 1


def row(time, user, step, attempt, status, kind="write", replayed=0):
    return probe.Try(time, user, kind, status, 100, int(status == 201), "", step, attempt, replayed)


def test_first_failures_and_final_failures_are_counted_apart():
    rows = [row(0, 1, 1, 1, 201),
            row(1, 2, 1, 1, 503), row(2, 2, 1, 2, 201, replayed=1),
            *(row(3 + n, 3, 1, n, 503) for n in range(1, 7)),
            row(20, 1, 2, 1, 201),
            row(21, 2, 2, 1, 503)]  # still retrying when the run ended
    result = probe.measure(rows, "jitter")
    write = result["kinds"]["write"]
    assert (write["steps"], write["failed_first"], write["failed_after"]) == (4, 2, 1)
    assert write["tries"] == 10
    assert (result["cut_off"], result["replayed"], result["logged_out"]) == (1, 1, 0)
    # From the first failed step at 1 s, or the only lost one at 4 s, to the success at 20 s.
    assert (write["trouble_first"], write["trouble_after"]) == (19.1, 16.1)


def test_without_retries_every_failure_is_final():
    result = probe.measure([row(0, 1, 1, 1, 201), row(1, 1, 2, 1, 503)], "none")
    assert result["cut_off"] == 0
    assert result["kinds"]["write"]["failed_after"] == 1


def test_busiest_moment():
    assert probe.busiest([], 1) == 0
    assert probe.busiest([0, 0.05, 0.09, 0.1, 5], 0.1) == 3
