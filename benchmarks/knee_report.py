"""Reads the knee runs' k6 summaries (benchmarks/k6/booking_knee.js) and prints the table and the knee.

    python benchmarks/knee_report.py benchmarks/out/knee     # exit 0; the verdict is in the table

A rate keeps up when p95 of the booking is within the 500 ms SLO, at most 0.5 % failed, k6 dropped nothing, and
payment kept pace: when the rate ended, at most five seconds of its bookings were still waiting for payment
(drain-<rate>.json, written by benchmarks/drain.py after each rate). The knee is the highest rate that kept up, with
the first that did not beside it.
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

# Bookings still waiting for payment when a rate ends, in seconds of that rate, for payment to have kept pace.
PAYMENT_LAG_SECONDS = 5


def metric(data: dict, name: str, field: str, default: float = 0.0) -> float:
    return float(data["metrics"].get(name, {}).get("values", {}).get(field, default))


def failed_by_status(data: dict) -> dict[str, int]:
    """bookings_failed_<status> counters from booking_knee.js, and the 503s the gateway's pool refused."""
    counts = {}
    for name, values in data["metrics"].items():
        if name.startswith("bookings_failed_") and values.get("values", {}).get("count"):
            counts[name.removeprefix("bookings_failed_")] = int(values["values"]["count"])
    busy = int(metric(data, "bookings_refused_upstream_busy", "count"))
    if busy:
        counts["upstream-busy"] = busy
    return counts


def main() -> None:
    directory = Path(sys.argv[1])
    rows = []
    for path in sorted(directory.glob("knee-*.json"), key=lambda p: int(re.search(r"(\d+)", p.stem).group(1))):
        data = json.loads(path.read_text())
        rate = int(re.search(r"(\d+)", path.stem).group(1))
        accepted, failed = metric(data, "bookings_accepted", "count"), metric(data, "bookings_failed", "count")
        dropped = metric(data, "dropped_iterations", "count")
        total = accepted + failed
        p95 = metric(data, "booking_duration", "p(95)")
        drain_file = directory / f"drain-{rate}.json"
        drain = json.loads(drain_file.read_text()) if drain_file.exists() else None
        waiting = drain["at_start"]["awaiting_payment"] if drain else None
        paid_up = drain is not None and drain["drained"] and waiting <= PAYMENT_LAG_SECONDS * rate
        keeps_up = p95 <= 500 and (failed / total if total else 1) <= 0.005 and dropped == 0 and paid_up
        rows.append({"rate": rate, "achieved": round(accepted / (total / rate) if total else 0, 1) if total else 0,
                     "accepted": int(accepted), "failed": int(failed), "dropped": int(dropped),
                     "p50": round(metric(data, "booking_duration", "med"), 1), "p95": round(p95, 1),
                     "p99": round(metric(data, "booking_duration", "p(99)"), 1),
                     "waiting_for_payment": waiting, "drained_seconds": drain["seconds"] if drain else None,
                     "drained": drain["drained"] if drain else None, "keeps_up": keeps_up,
                     "failed_by_status": failed_by_status(data)})
    print("| Offered /s | Accepted | Failed | Dropped by k6 | p50 ms | p95 ms | p99 ms | Waiting for payment at the end "
          "| Paid up in s | Keeps up |")
    print("| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |")
    for r in rows:
        paid = "not measured" if r["drained"] is None else (r["drained_seconds"] if r["drained"] else
                                                             f"not in {r['drained_seconds']}")
        waiting = "not measured" if r["waiting_for_payment"] is None else r["waiting_for_payment"]
        print(f"| {r['rate']} | {r['accepted']} | {r['failed']} | {r['dropped']} | {r['p50']} | {r['p95']} | "
              f"{r['p99']} | {waiting} | {paid} | {'yes' if r['keeps_up'] else 'no'} |")
    failures = [r for r in rows if r["failed_by_status"]]
    if failures:
        print()
        print("Failed bookings by status (0: no response; upstream-busy: refused by the gateway's pool, ADR 0049):")
        print()
        for r in failures:
            print(f"- {r['rate']}/s: " + ", ".join(f"{status} {count}" for status, count in r["failed_by_status"].items()))
    kept = [r["rate"] for r in rows if r["keeps_up"]]
    missed = [r["rate"] for r in rows if not r["keeps_up"]]
    print()
    print(f"Knee: {max(kept) if kept else 'below the first rate'} bookings/s kept up"
          + (f"; {min(m for m in missed if not kept or m > max(kept))}/s did not." if missed else
             "; every rate tried kept up."))
    (directory / "knee.json").write_text(json.dumps(rows, indent=2))


if __name__ == "__main__":
    main()
