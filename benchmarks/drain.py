"""Waits until the stack has worked off what it accepted, and says how long that took (ADR 0045).

Past the knee the gateway accepts bookings faster than payments and events keep up. Drained means:
- no shipment is waiting for payment (logistics' database);
- no event is waiting in either outbox (logistics' and banking's).

    python benchmarks/drain.py --json drain.json [--timeout 1800]

Needs the default stack and Docker. Exits 1 if the stack has not drained by the timeout.
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
import time
from pathlib import Path

REPOSITORY = Path(__file__).resolve().parent.parent
COMPOSE = ["docker", "compose", "--project-directory", str(REPOSITORY)]
QUERIES = {
    "awaiting_payment": ("logistics", "SELECT count(*) FROM shipments WHERE status = 'AWAITING_PAYMENT'"),
    "logistics_outbox": ("logistics", "SELECT count(*) FROM event_outbox WHERE published_at IS NULL"),
    "banking_outbox": ("banking", "SELECT count(*) FROM event_outbox WHERE published_at IS NULL"),
}


def count(database: str, statement: str) -> int:
    result = subprocess.run([*COMPOSE, "exec", "-T", f"{database}-db", "sh", "-c",
                             f'psql -U "$POSTGRES_USER" -d {database} -v ON_ERROR_STOP=1 -qtAXc "{statement}"'],
                            capture_output=True, text=True, timeout=60)
    if result.returncode != 0:
        raise RuntimeError(f"{database}: {(result.stderr + result.stdout).strip()[-300:]}")
    return int(result.stdout.strip())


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
