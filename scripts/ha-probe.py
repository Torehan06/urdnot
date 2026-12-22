#!/usr/bin/env python3
"""Week 12: act like dozens of users from outside the cluster and record every request.

  scripts/ha-probe.py run --url http://IP --host NAME --seconds 300 --out DIR
  scripts/ha-probe.py verify --url http://IP --host NAME --out DIR

run     each user logs in, then keeps reading its session, listing records and
        (every 10th step) writing one record. The clan secret comes from the
        environment variable CLAN_SECRET. Writes DIR/requests.csv.
verify  asks which confirmed records still exist. Any missing one is lost data.
"""
import argparse
import csv
import http.client
import json
import os
import random
import sys
import threading
import time
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import urlsplit


def call(target, host, method, path, body=None, headers=None, timeout=5):
    """One request on a new connection, as a new visitor would make it."""
    started = time.time()
    clock = time.monotonic()
    status, text, cookie = 0, b"", None
    conn = http.client.HTTPConnection(target.hostname, target.port or 80, timeout=timeout)
    try:
        conn.request(method, path, json.dumps(body) if body else None,
                     {"Host": host, "Content-Type": "application/json", **(headers or {})})
        answer = conn.getresponse()
        text = answer.read()
        status = answer.status
        cookie = answer.getheader("Set-Cookie")
    except (OSError, http.client.HTTPException):
        status = 0  # no HTTP answer: refused, reset or timed out
    finally:
        conn.close()
    return started, status, round((time.monotonic() - clock) * 1000), text, cookie


def user(number, args, target, stop, rows, lock):
    secret = os.environ["CLAN_SECRET"]
    cookie = None
    step = random.randrange(10)
    stop.wait(random.random() * args.think)
    while not stop.is_set():
        step += 1
        record = ""
        if cookie is None:
            kind = "login"
            result = call(target, args.host, "POST", "/api/session", {"name": f"user-{number}"})
            ok = result[1] == 201
            if ok:
                cookie = result[4].split(";")[0]
        elif step % 10 == 0:
            kind = "write"
            result = call(target, args.host, "POST", "/api/hollows",
                          {"name": f"user-{number}", "text": "ha-probe"},
                          {"X-Clan-Secret": secret})
            ok = result[1] == 201
            if ok:
                record = json.loads(result[3])["id"]
        elif step % 2:
            kind = "session"
            result = call(target, args.host, "GET", "/api/session", headers={"Cookie": cookie})
            ok = result[1] == 200
            if result[1] == 401:
                cookie = None  # logged out: the session was lost
        else:
            kind = "page"
            result = call(target, args.host, "GET", "/")
            ok = result[1] == 200
        with lock:
            rows.append((result[0], number, kind, result[1], result[2], int(ok), record))
        stop.wait(args.think * (0.5 + random.random()))


def outage(rows):
    """Longest stretch, in seconds, between the first failure and the next success of one kind."""
    worst, began = 0.0, None
    for row in rows:
        end = row[0] + row[4] / 1000
        if not row[5]:
            began = row[0] if began is None else began
        elif began is not None and row[0] > began:
            worst, began = max(worst, end - began), None
    if began is not None:
        worst = max(worst, rows[-1][0] + rows[-1][4] / 1000 - began)
    return worst


def report(rows):
    lines = [f"{'kind':8} {'requests':>8} {'failed':>7} {'success':>8} {'p50 ms':>7} {'p95 ms':>7} {'trouble s':>9}"]
    for kind in ("all", "page", "session", "login", "write"):
        some = [r for r in rows if kind in ("all", r[2])]
        if not some:
            continue
        failed = sum(1 for r in some if not r[5])
        times = sorted(r[4] for r in some)
        lines.append(f"{kind:8} {len(some):8} {failed:7} {100 * (1 - failed / len(some)):7.3f}% "
                     f"{times[len(times) // 2]:7} {times[int(len(times) * .95)]:7} "
                     f"{'' if kind == 'all' else format(outage(some), '.1f'):>9}")
    logged_out = sum(1 for r in rows if r[2] == "session" and r[3] == 401)
    lines.append(f"users logged out by a lost session: {logged_out}")
    return "\n".join(lines)


def run(args, target):
    rows, lock, stop = [], threading.Lock(), threading.Event()
    threads = [threading.Thread(target=user, args=(n, args, target, stop, rows, lock), daemon=True)
               for n in range(args.users)]
    for thread in threads:
        thread.start()
    try:
        deadline = time.monotonic() + args.seconds
        while time.monotonic() < deadline and not (args.out / "stop").exists():
            time.sleep(0.5)
    except KeyboardInterrupt:
        pass
    stop.set()
    for thread in threads:
        thread.join(timeout=8)
    with lock:
        rows = sorted(rows)
    with open(args.out / "requests.csv", "w", newline="", encoding="utf-8") as handle:
        out = csv.writer(handle)
        out.writerow(["time_utc", "user", "kind", "status", "ms", "ok", "record_id"])
        for row in rows:
            stamp = datetime.fromtimestamp(row[0], timezone.utc).isoformat(timespec="milliseconds")
            out.writerow([stamp, *row[1:]])
    text = f"{args.users} users, {args.seconds} s\n{report(rows)}"
    (args.out / "summary.txt").write_text(text + "\n", encoding="utf-8")
    print(text)


def verify(args, target):
    with open(args.out / "requests.csv", encoding="utf-8") as handle:
        confirmed = {r["record_id"] for r in csv.DictReader(handle) if r["record_id"]}
    result = call(target, args.host, "GET", "/api/hollows", timeout=30)
    if result[1] != 200:
        sys.exit(f"cannot list records: HTTP {result[1]}")
    lost = confirmed - {r["id"] for r in json.loads(result[3])}
    text = f"confirmed writes: {len(confirmed)}, lost: {len(lost)}"
    print(text)
    with open(args.out / "summary.txt", "a", encoding="utf-8") as handle:
        handle.write(text + "\n")
    sys.exit(1 if lost else 0)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("action", choices=["run", "verify"])
    parser.add_argument("--url", required=True)
    parser.add_argument("--host", required=True)
    parser.add_argument("--users", type=int, default=50)
    parser.add_argument("--think", type=float, default=2.0, help="average pause between a user's requests")
    parser.add_argument("--seconds", type=int, default=300)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    (run if args.action == "run" else verify)(args, urlsplit(args.url))


if __name__ == "__main__":
    main()
