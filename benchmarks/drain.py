"""Waits until the stack has worked off what it accepted, and says how long that took (ADR 0045).

Past the knee the gateway accepts bookings faster than payments and events keep up. Drained means:
- no shipment is waiting for payment (logistics' database);
- no event is waiting in either outbox (logistics' and banking's).

    python benchmarks/drain.py --json drain.json [--timeout 1800]

Needs the default stack and Docker, or FREIGHTFLOW_TARGET for kind or staging (scripts/cluster.py). Exits 1 if the
stack has not drained by the timeout.
"""
from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))
import cluster  # noqa: E402

QUERIES = {
    "awaiting_payment": ("logistics", "SELECT count(*) FROM shipments WHERE status = 'AWAITING_PAYMENT'"),
    "logistics_outbox": ("logistics", "SELECT count(*) FROM event_outbox WHERE published_at IS NULL"),
    "banking_outbox": ("banking", "SELECT count(*) FROM event_outbox WHERE published_at IS NULL"),
}


def count(database: str, statement: str) -> int:
    return cluster.count(database, statement)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--json", help="write the result here")
    parser.add_argument("--timeout", type=int, default=1800, help="seconds")
    args = parser.parse_args()

    started = time.monotonic()
    first = None
    while True:
        now = {name: count(*query) for name, query in QUERIES.items()}
        first = first or now
        elapsed = time.monotonic() - started
        print(f"{elapsed:6.0f} s  " + "  ".join(f"{name} {value}" for name, value in now.items()), flush=True)
        drained = not any(now.values())
        if drained or elapsed > args.timeout:
            break
        time.sleep(5)
    result = {"drained": drained, "seconds": round(elapsed), "at_start": first, "at_end": now}
    if args.json:
        Path(args.json).write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    print(f"drained in {elapsed:.0f} s" if drained else f"not drained after {elapsed:.0f} s: {now}")
    sys.exit(0 if drained else 1)


if __name__ == "__main__":
    main()
