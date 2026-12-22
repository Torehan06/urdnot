#!/usr/bin/env python3
"""Week 12: act like dozens of users from outside the cluster and record every request.

  scripts/ha-probe.py run --url http://IP --host NAME --seconds 300 --retry jitter --out DIR
  scripts/ha-probe.py verify --url http://IP --host NAME --out DIR
  scripts/ha-probe.py compare DIR...

run      each user logs in, then keeps reading its session, loading the page and
         (every 10th step) writing one record. A step that fails for a reason
         that may pass is tried again as --retry says:
           none     never
           backoff  after 0.25, 0.5, 1, 2 and 4 seconds
           jitter   the same waits, each multiplied by a random 0.5 to 1.5
         All tries of one write carry the same Idempotency-Key. The clan secret
         comes from the environment variable CLAN_SECRET. Writes DIR/requests.csv
         with one line for each try.
verify   asks which records exist. A confirmed one that is missing is lost data. One
         that is there twice was stored by a retry again.
compare  one table from many runs: the median and the range of each retry mode.
"""
import argparse
from collections import Counter, defaultdict, namedtuple
import csv
import http.client
import json
import os
import random
import statistics
import sys
import threading
import time
import uuid
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import urlsplit


# No answer, or an answer that says "not now". Others, such as 401 or 422, would only repeat.
RETRYABLE = {0, 429, 502, 503, 504}
FIRST_WAIT, LONGEST_WAIT, RETRIES = 0.25, 4.0, 5
FIELDS = ["time_utc", "user", "kind", "status", "ms", "ok", "record_id", "step", "attempt", "replayed"]
Try = namedtuple("Try", ["time", *FIELDS[1:]])


def wait_before(retry, mode):
    """Seconds to wait before retry 1, 2, 3...

    The jitter is centred on the plain wait, so both modes wait equally long on average
    and a difference between them comes from the spreading alone.
    """
    wait = min(LONGEST_WAIT, FIRST_WAIT * 2 ** (retry - 1))
    return wait * random.uniform(0.5, 1.5) if mode == "jitter" else wait


def call(target, host, method, path, body=None, headers=None, timeout=5):
    """One request on a new connection, as a new visitor would make it."""
    started = time.time()
    clock = time.monotonic()
    status, text, cookie, replayed = 0, b"", None, False
    conn = http.client.HTTPConnection(target.hostname, target.port or 80, timeout=timeout)
    try:
        conn.request(method, path, json.dumps(body) if body else None,
                     {"Host": host, "Content-Type": "application/json", **(headers or {})})
        answer = conn.getresponse()
        text = answer.read()
        status = answer.status
        cookie = answer.getheader("Set-Cookie")
        replayed = answer.getheader("Idempotent-Replayed") == "true"
    except (OSError, http.client.HTTPException):
        status = 0  # no HTTP answer: refused, reset or timed out
    finally:
        conn.close()
    return started, status, round((time.monotonic() - clock) * 1000), text, cookie, replayed


def attempts(args, target, stop, save, number, kind, step, expected, method, path, body=None, headers=None):
    """One step of one user, with its retries. Returns the last answer."""
    for attempt in range(1, RETRIES + 2):
        started, status, ms, text, cookie, replayed = call(target, args.host, method, path, body, headers)
        ok = status == expected
        record = json.loads(text)["id"] if ok and kind == "write" else ""
        save(Try(started, number, kind, status, ms, int(ok), record, step, attempt, int(replayed)))
        if ok or args.retry == "none" or status not in RETRYABLE or attempt > RETRIES:
            break
        # The run ending also ends the retries. report() leaves such a step out.
        if stop.wait(wait_before(attempt, args.retry)):
            break
    return ok, status, cookie


def user(number, args, target, stop, save):
    secret = os.environ["CLAN_SECRET"]
    cookie = None
    turn = random.randrange(10)
    step = 0
    stop.wait(random.random() * args.think)
    while not stop.is_set():
        turn += 1
        step += 1
        go = (args, target, stop, save, number)
        if cookie is None:
            ok, _, answer = attempts(*go, "login", step, 201, "POST", "/api/session", {"name": f"user-{number}"})
            if ok:
                cookie = answer.split(";")[0]
        elif turn % 10 == 0:
            # Made once per write, not once per try. The text carries it too, so that
            # verify can recognise a record that was stored twice.
            key = str(uuid.uuid4())
            attempts(*go, "write", step, 201, "POST", "/api/hollows",
                     {"name": f"user-{number}", "text": f"ha-probe {key}"},
                     {"X-Clan-Secret": secret, "Idempotency-Key": key})
        elif turn % 2:
            _, status, _ = attempts(*go, "session", step, 200, "GET", "/api/session", headers={"Cookie": cookie})
            if status == 401:
                cookie = None  # logged out: the session was lost
        else:
            attempts(*go, "page", step, 200, "GET", "/")
        stop.wait(args.think * (0.5 + random.random()))


def outage(steps):
    """Longest stretch, in seconds, from a failed step to the end of the next one that worked."""
    worst, began, end = 0.0, None, 0.0
    for tries in sorted(steps, key=lambda tries: tries[0].time):
        began_now, end = tries[0].time, tries[-1].time + tries[-1].ms / 1000
        if not tries[-1].ok:
            began = began_now if began is None else began
        elif began is not None and began_now > began:
            worst, began = max(worst, end - began), None
    return max(worst, end - began) if began is not None else worst


def busiest(times, width):
    """Most events inside any window of that many seconds."""
    times, best, left = sorted(times), 0, 0
    for right, moment in enumerate(times):
        while moment - times[left] >= width:
            left += 1
        best = max(best, right - left + 1)
    return best


def measure(rows, retry):
    """Numbers per kind of step. A step counts once, however many tries it took."""
    steps = defaultdict(list)
    for row in sorted(rows, key=lambda row: row.time):
        steps[row.user, row.step].append(row)
    # The run ended while these were still waiting to try again: neither worked nor failed.
    cut = [key for key, tries in steps.items() if retry != "none" and not tries[-1].ok
           and tries[-1].status in RETRYABLE and len(tries) <= RETRIES]
    for key in cut:
        del steps[key]
    kinds = {}
    for kind in ("all", "page", "session", "login", "write"):
        some = [tries for tries in steps.values() if kind in ("all", tries[0].kind)]
        if not some:
            continue
        waits = sorted(t[-1].time + t[-1].ms / 1000 - t[0].time for t in some if t[-1].ok)
        kinds[kind] = {
            "steps": len(some),
            "failed_first": sum(not t[0].ok for t in some),
            "failed_after": sum(not t[-1].ok for t in some),
            "tries": sum(len(t) for t in some),
            "wait_p50": round(waits[len(waits) // 2], 3) if waits else None,
            "wait_p99": round(waits[int(len(waits) * .99)], 3) if waits else None,
            "trouble_first": round(outage([t[:1] for t in some]), 1),
            "trouble_after": round(outage(some), 1),
        }
    again = [row.time for row in rows if row.attempt > 1]
    return {
        "retry": retry, "kinds": kinds, "cut_off": len(cut),
        "retries": len(again), "retries_100ms": busiest(again, .1), "retries_1s": busiest(again, 1),
        "tries_1s": busiest([row.time for row in rows], 1),
        "logged_out": sum(row.kind == "session" and row.status == 401 for row in rows),
        # The first try had stored the record and only its answer was lost.
        "replayed": len({(row.user, row.step) for row in rows if row.replayed}),
    }


def report(result):
    lines = [f"{'':8} {'':>7} {'failed':>7} {'failed':>7} {'success':>8} {'':>6} {'p50':>6} {'p99':>6} {'trouble s':>9} {'trouble s':>9}",
             f"{'kind':8} {'steps':>7} {'1st try':>7} {'in end':>7} {'in end':>8} {'tries':>6} {'s':>6} {'s':>6} {'1st try':>9} {'in end':>9}"]
    for kind, k in result["kinds"].items():
        trouble = ("", "") if kind == "all" else (k["trouble_first"], k["trouble_after"])
        lines.append(f"{kind:8} {k['steps']:7} {k['failed_first']:7} {k['failed_after']:7} "
                     f"{100 * (1 - k['failed_after'] / k['steps']):7.3f}% {k['tries']:6} "
                     f"{k['wait_p50'] or 0:6.2f} {k['wait_p99'] or 0:6.2f} {trouble[0]:>9} {trouble[1]:>9}")
    lines.append(f"retries: {result['retries']}, at most {result['retries_100ms']} within 0.1 s "
                 f"and {result['retries_1s']} within 1 s; all tries at most {result['tries_1s']} within 1 s")
    lines.append(f"writes already stored when they were retried: {result['replayed']}")
    lines.append(f"steps left out because the run ended during their retries: {result['cut_off']}")
    lines.append(f"users logged out by a lost session: {result['logged_out']}")
    return "\n".join(lines)


def save_result(out, result):
    (out / "result.json").write_text(json.dumps(result, indent=1) + "\n", encoding="utf-8")


def run(args, target):
    rows, lock, stop = [], threading.Lock(), threading.Event()

    def save(row):
        with lock:
            rows.append(row)

    threads = [threading.Thread(target=user, args=(n, args, target, stop, save), daemon=True)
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
    patience = time.monotonic() + 8
    for thread in threads:
        thread.join(timeout=max(0, patience - time.monotonic()))
    with lock:
        rows = sorted(rows)
    with open(args.out / "requests.csv", "w", newline="", encoding="utf-8") as handle:
        out = csv.writer(handle)
        out.writerow(FIELDS)
        for row in rows:
            stamp = datetime.fromtimestamp(row.time, timezone.utc).isoformat(timespec="milliseconds")
            out.writerow([stamp, *row[1:]])
    result = {"users": args.users, "seconds": args.seconds, **measure(rows, args.retry)}
    save_result(args.out, result)
    text = f"{args.users} users, {args.seconds} s, retry: {args.retry}\n{report(result)}"
    (args.out / "summary.txt").write_text(text + "\n", encoding="utf-8")
    print(text)


def verify(args, target):
    with open(args.out / "requests.csv", encoding="utf-8") as handle:
        confirmed = {r["record_id"] for r in csv.DictReader(handle) if r["record_id"]}
    result = call(target, args.host, "GET", "/api/hollows", timeout=30)
    if result[1] != 200:
        sys.exit(f"cannot list records: HTTP {result[1]}")
    records = json.loads(result[3])
    lost = len(confirmed - {r["id"] for r in records})
    texts = Counter(r["text"] for r in records if r["text"].startswith("ha-probe "))
    double = sum(count - 1 for count in texts.values())
    numbers = json.loads((args.out / "result.json").read_text(encoding="utf-8"))
    save_result(args.out, {**numbers, "confirmed": len(confirmed), "lost": lost, "stored_twice": double})
    text = f"confirmed writes: {len(confirmed)}, lost: {lost}, stored twice: {double}"
    print(text)
    with open(args.out / "summary.txt", "a", encoding="utf-8") as handle:
        handle.write(text + "\n")
    sys.exit(1 if lost or double else 0)


def compare(folders):
    """Runs are grouped by the failure at the end of their folder name and by retry mode."""
    groups = defaultdict(list)
    for folder in folders:
        result = json.loads((folder / "result.json").read_text(encoding="utf-8"))
        groups[folder.name.split("-")[1], result["retry"]].append(result)

    def spread(values, digits=0):
        values = [v for v in values if v is not None]
        if not values:
            return "-"
        low, middle, high = (f"{v:.{digits}f}" for v in (min(values), statistics.median(values), max(values)))
        return middle if low == high else f"{middle} ({low}-{high})"

    order = ["none", "backoff", "jitter"]
    print("| Failure | Retry | Runs | Failed on 1st try, % | Failed in the end, % | Writes failed in the end, % "
          "| Trouble for writes, s | Retries | Most within 0.1 s | Lost | Stored twice |")
    print("|---|---|---|---|---|---|---|---|---|---|---|")
    for (failure, retry), runs in sorted(groups.items(), key=lambda g: (g[0][0], order.index(g[0][1]))):
        def share(kind, field):
            return spread([100 * r["kinds"][kind][field] / r["kinds"][kind]["steps"] for r in runs], 2)
        print(f"| {failure} | {retry} | {len(runs)} | {share('all', 'failed_first')} | {share('all', 'failed_after')} "
              f"| {share('write', 'failed_after')} | {spread([r['kinds']['write']['trouble_after'] for r in runs], 1)} "
              f"| {spread([r['retries'] for r in runs])} | {spread([r['retries_100ms'] for r in runs])} "
              f"| {sum(r.get('lost', 0) for r in runs)} of {sum(r.get('confirmed', 0) for r in runs)} "
              f"| {sum(r.get('stored_twice', 0) for r in runs)} |")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    actions = parser.add_subparsers(dest="action", required=True)
    for name in ("run", "verify"):
        action = actions.add_parser(name)
        action.add_argument("--url", required=True)
        action.add_argument("--host", required=True)
        action.add_argument("--out", type=Path, required=True)
        if name == "run":
            action.add_argument("--users", type=int, default=50)
            action.add_argument("--think", type=float, default=2.0, help="average pause between a user's steps")
            action.add_argument("--seconds", type=int, default=300)
            action.add_argument("--retry", choices=["none", "backoff", "jitter"], default="jitter")
    actions.add_parser("compare").add_argument("folders", type=Path, nargs="+")
    args = parser.parse_args()
    if args.action == "compare":
        compare(args.folders)
        return
    args.out.mkdir(parents=True, exist_ok=True)
    (run if args.action == "run" else verify)(args, urlsplit(args.url))


if __name__ == "__main__":
    main()
