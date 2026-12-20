"""Transfer load generator for B6 (failure experiment) and B9 (three load levels).

Environment (same names as the reference script, plus optional extras):
  API_URL, ADMIN_TOKEN, SENDER_ID, RECEIVER_ID  required for every run
  REQUEST_COUNT=50     number of transfers (count mode)
  CONCURRENCY=5        parallel clients
  DURATION_SECONDS=0   if > 0: keep sending for this many seconds instead (B6)
  AMOUNT=1.00          amount of every transfer
  PAUSE_MS=0           pause of each client between its requests (small steady workload)
  TIMELINE=0           1 = also print one line per second (on in duration mode)

Every request uses a fresh Idempotency-Key. A request that times out or loses
its connection is recorded as an error instead of stopping the run, so a
node-failure experiment still produces a complete result.
"""
import collections
import datetime as dt
import os
import statistics
import threading
import time
import uuid

import httpx

base = os.getenv("API_URL", "http://localhost:8000")
token = os.environ["ADMIN_TOKEN"]
sender = os.environ["SENDER_ID"]
receiver = os.environ["RECEIVER_ID"]
count = int(os.getenv("REQUEST_COUNT", "50"))
workers = int(os.getenv("CONCURRENCY", "5"))
duration = float(os.getenv("DURATION_SECONDS", "0"))
amount = os.getenv("AMOUNT", "1.00")
pause = float(os.getenv("PAUSE_MS", "0")) / 1000
timeline = os.getenv("TIMELINE", "1" if duration else "0") == "1"
headers = {"X-Admin-Token": token}

results = []            # (offset_seconds, status, latency_ms, detail)
lock = threading.Lock()
issued = 0
started = time.perf_counter()
wall_start = dt.datetime.now(dt.timezone.utc)

def next_ticket():
    """Count mode: hand out request numbers until REQUEST_COUNT is reached."""
    global issued
    with lock:
        if issued >= count:
            return False
        issued += 1
        return True

def keep_going():
    if duration:
        return time.perf_counter() - started < duration
    return next_ticket()

def client_loop():
    with httpx.Client(base_url=base, timeout=30) as http:
        while keep_going():
            sent = time.perf_counter()
            try:
                response = http.post("/transfers", headers={**headers, "Idempotency-Key": str(uuid.uuid4())},
                                     json={"from_account": sender, "to_account": receiver, "amount": amount})
                status = response.status_code
                detail = "" if status in (200, 201) else response.text[:120]
            except httpx.HTTPError as exc:          # timeout, refused, connection reset
                status, detail = type(exc).__name__, str(exc)[:120]
            latency = (time.perf_counter() - sent) * 1000
            with lock:
                results.append((sent - started, status, latency, detail))
            if pause:
                time.sleep(pause)

threads = [threading.Thread(target=client_loop) for _ in range(workers)]
for t in threads:
    t.start()
for t in threads:
    t.join()
elapsed = time.perf_counter() - started

ok = [r for r in results if r[1] in (200, 201)]
errors = [r for r in results if r[1] not in (200, 201)]
latencies = sorted(r[2] for r in ok) or [0.0]
p95 = latencies[min(len(latencies) - 1, int(0.95 * len(latencies)))]

if timeline:
    print("second  wall_clock_utc  ok  errors  median_ok_ms  statuses")
    buckets = collections.defaultdict(list)
    for r in results:
        buckets[int(r[0])].append(r)
    for second in range(int(elapsed) + 1):
        rows = buckets.get(second, [])
        good = sorted(r[2] for r in rows if r[1] in (200, 201))
        stamp = (wall_start + dt.timedelta(seconds=second)).strftime("%H:%M:%S")
        statuses = dict(collections.Counter(str(r[1]) for r in rows))
        median = round(statistics.median(good), 1) if good else "-"
        print(f"{second:>6}  {stamp:>14}  {len(good):>2}  {len(rows) - len(good):>6}  "
              f"{median:>12}  {statuses}")

first_errors = collections.OrderedDict()
for r in sorted(errors):
    first_errors.setdefault(str(r[1]), (round(r[0], 1), r[3]))

print({"requests": len(results), "concurrency": workers, "seconds": round(elapsed, 2),
       "requests_per_second": round(len(results) / elapsed, 2) if elapsed else 0,
       "median_ms": round(statistics.median(latencies), 2), "p95_ms": round(p95, 2),
       "errors": len(errors),
       "status_counts": dict(collections.Counter(str(r[1]) for r in results)),
       "started_utc": wall_start.strftime("%Y-%m-%d %H:%M:%S"),
       "first_error_at_second": {k: v[0] for k, v in first_errors.items()},
       "error_examples": {k: v[1] for k, v in first_errors.items()}})
