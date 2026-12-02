"""The restore drill (ADR 0046, docs/runbooks/restore.md): banking restored twice, each measured.

1. To a point in time. Bookings before and after the point T, then banking restored to T. RTO is the time from
   stopping banking until the gateway serves its accounts again. The restored database must hold exactly the holds
   that existed at T.
2. The worst case for the first: banking's database crashes and loses its volume the moment the restored database is
   up. Restored to the latest archived WAL, it must hold exactly the holds the first restore left: none that the
   first restore rolled back may come back (ADR 0046).
3. To the latest archived WAL, after its database crashed (SIGKILL) and its volume was lost (emptied). RPO is what the
   archive did not have yet: the holds lost, and the age of the oldest of them at the crash.

From the first restore on, banking's archiver is sampled every 5 s (pg_stat_archiver and the segments waiting in
pg_wal/archive_status), so a crash's RPO can be read against what had been switched and what had been archived.

After each, scripts/after_restore.py puts the stack back in step: sequences moved past the topics, a REAUTHORISE
for every hold the restore lost. Then nothing may be paid twice: every shipment has at most one active hold, the
ledger reconciles, and the invariant auditor passes. after_restore.py run a second time must change nothing.

    python scripts/restore_drill.py --json restore.json

Needs the default stack (with its backups) and Docker.
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
import threading
import time
import urllib.error
from datetime import datetime, timezone
from pathlib import Path

REPOSITORY = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPOSITORY / "benchmarks"))
sys.path.insert(0, str(REPOSITORY / "scripts"))
import events_to_email as harness  # noqa: E402

COMPOSE = ["docker", "compose", "--project-directory", str(REPOSITORY)]
BATCH = 10


def log(message: str) -> None:
    print(f"{datetime.now(timezone.utc):%H:%M:%S} {message}", flush=True)


def compose(*args: str) -> str:
    result = subprocess.run([*COMPOSE, *args], capture_output=True, text=True, timeout=1800)
    if result.returncode != 0:
        # pgBackRest and the scripts report on stdout; both, so a refusal is never an empty message.
        raise RuntimeError(f"compose {' '.join(args)}: {(result.stdout + result.stderr).strip()[-1500:]}")
    return result.stdout


def sql(database: str, statement: str) -> str:
    return compose("exec", "-T", f"{database}-db", "sh", "-c",
                   f'psql -U "$POSTGRES_USER" -d {database} -v ON_ERROR_STOP=1 -qtAXc "{statement}"').strip()


def holds() -> dict[str, float]:
    """Every hold's id with the epoch of its creation."""
    rows = sql("banking", "SELECT id || ' ' || extract(epoch FROM created_at) FROM holds")
    return {hold: float(created) for hold, created in (row.split() for row in rows.splitlines() if row)}


class ArchiverSamples:
    """pg_stat_archiver and the .ready files every 5 s, in a thread, until stopped; nothing while the database is
    down."""

    QUERY = ("SELECT json_build_object('timeline', (SELECT timeline_id FROM pg_control_checkpoint()), "
             "'current_wal', pg_walfile_name(pg_current_wal_insert_lsn()), 'archived_count', archived_count, "
             "'last_archived_wal', last_archived_wal, 'last_archived_time', last_archived_time, "
             "'failed_count', failed_count, 'last_failed_wal', last_failed_wal, "
             "'last_failed_time', last_failed_time) FROM pg_stat_archiver")

    def __init__(self) -> None:
        self.samples: list[dict] = []
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._run, daemon=True)

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> list[dict]:
        self._stop.set()
        self._thread.join(timeout=60)
        return self.samples

    def _run(self) -> None:
        while not self._stop.wait(5):
            at = datetime.now(timezone.utc).isoformat(timespec="seconds")
            try:
                out = compose("exec", "-T", "banking-db", "sh", "-c",
                              f'psql -U "$POSTGRES_USER" -d banking -qtAXc "{self.QUERY}" && '
                              'ls "$PGDATA/pg_wal/archive_status"').splitlines()
            except Exception:  # noqa: BLE001 the database is down for a restore
                continue
            sample = {"at": at, **json.loads(out[0])}
            sample["ready"] = [name[:-len(".ready")] for name in out[1:] if name.endswith(".ready")]
            self.samples.append(sample)


def pgbackrest(*args: str) -> str:
    return compose("exec", "-T", "banking-db", "pgbackrest", "--config=/tmp/pgbackrest/pgbackrest.conf",
                   "--stanza=banking", *args)


def backup_on_current_timeline(started: float, timeout: float = 300) -> float | None:
    """Seconds from the restore's start until banking's latest backup is on its current timeline (start.sh takes one
    when a restore promotes a new timeline, ADR 0046); None if it is not there in time."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        timeline = int(sql("banking", "SELECT timeline_id FROM pg_control_checkpoint()"))
        backups = json.loads(pgbackrest("info", "--output=json"))[0].get("backup", [])
        if backups and int(backups[-1]["archive"]["start"][:8], 16) == timeline:
            return round(time.monotonic() - started, 1)
        time.sleep(5)
    return None


def crash_and_restore_latest() -> float:
    """SIGKILLs banking's database, empties its volume and restores it to the latest archived WAL; returns once the
    restored database is healthy (restore.sh and start.sh have protected its timeline). Returns the monotonic time
    of the crash."""
    compose("kill", "-s", "SIGKILL", "banking-db")
    crashed = time.monotonic()
    compose("stop", "banking-service")
    # The volume is lost: emptied, not removed, so that the drill needs no rights over Docker's volumes. A crashed
    # database left on its volume would also keep postmaster.pid, which pgBackRest refuses to restore over.
    compose("run", "--rm", "--no-deps", "--entrypoint", "/bin/sh", "banking-db", "-c",
            'find "$PGDATA" -mindepth 1 -delete')
    compose("run", "--rm", "--no-deps", "--entrypoint", "/bin/sh", "banking-db",
            "/etc/freightflow/postgres/restore.sh")
    compose("up", "-d", "--wait", "--no-deps", "banking-db")
    return crashed


def book_one(account: str, run: str, index: int) -> str:
    """One booking, waiting out the gateway's booking budget (burst 10) as a client should: the drill measures the
    restore, not the rate limiter."""
    for _ in range(30):
        try:
            return harness.book(account, f"restore-{run}", index)[0]
        except urllib.error.HTTPError as refused:
            if refused.code != 429:
                raise
            time.sleep(float(refused.headers.get("Retry-After") or 1))
    raise RuntimeError(f"booking {index} still refused with 429 after 30 tries")


def book(account: str, run: str, offset: int) -> list[str]:
    trackings = [book_one(account, run, offset + i) for i in range(BATCH)]
    deadline = time.monotonic() + 180
    while time.monotonic() < deadline:
        statuses = [harness.call("customer-hanseatic-imports", "GET", f"/api/v1/shipments/track/{t}")["status"]
                    for t in trackings]
        if all(status == "BOOKED" for status in statuses):
            return trackings
        time.sleep(3)
    raise RuntimeError(f"bookings from {offset} were not all booked: {statuses}")


def serving_again(started: float) -> float:
    """Seconds from `started` until banking answers through the gateway."""
    deadline = time.monotonic() + 900
    while time.monotonic() < deadline:
        try:
            harness.call("operator", "GET", "/api/v1/approvals")
            return round(time.monotonic() - started, 1)
        except Exception:  # noqa: BLE001 not yet
            harness.TOKENS.forget("operator")
            time.sleep(2)
    raise RuntimeError("banking did not serve again within 15 minutes")


def after_restore(name: str) -> dict:
    out = REPOSITORY / f"after-restore-{name}.json"
    subprocess.run([sys.executable, str(REPOSITORY / "scripts" / "after_restore.py"), "banking", "--json", str(out)],
                   check=True, timeout=900)
    result = json.loads(out.read_text())
    out.unlink()
    return result


def settled_once() -> dict:
    """No shipment holds twice; every reauthorisation done; the ledger reconciles; every invariant holds."""
    deadline = time.monotonic() + 300
    while time.monotonic() < deadline:
        pending = sql("logistics", "SELECT count(*) FROM shipment_payments WHERE command = 'REAUTHORISE' "
                                   "AND status = 'PENDING'")
        if pending == "0":
            break
        time.sleep(5)
    twice = sql("banking", "SELECT count(*) FROM (SELECT reference FROM holds WHERE status = 'ACTIVE' "
                           "GROUP BY reference HAVING count(*) > 1) x")
    out = REPOSITORY / "restore-audit.json"
    audit = subprocess.run([sys.executable, str(REPOSITORY / "scripts" / "audit_invariants.py"), "--json", str(out)],
                           capture_output=True, text=True, timeout=1800)
    print(audit.stdout[-2500:], flush=True)
    verdict = json.loads(out.read_text()) if out.exists() else {"holds": False}
    out.unlink(missing_ok=True)
    return {"reauthorisations_pending": int(pending), "shipments_holding_twice": int(twice),
            "invariants_hold": verdict.get("holds"), "audit": verdict}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--json", required=True)
    args = parser.parse_args()
    run = str(int(time.time()))
    _, account = harness.setup(run)
    result: dict = {"batch": BATCH}

    log("bookings before the backup")
    book(account, run, 0)
    pgbackrest("backup", "--type=full")
    log("full backup taken; bookings before the point in time")
    book(account, run, 100)
    target = sql("banking", "SELECT to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS.US') || '+00'")
    holds_at_target = int(sql("banking", "SELECT count(*) FROM holds"))
    # A commit after T, so that recovery has a record past the target to stop at.
    time.sleep(2)
    log(f"T = {target}, {holds_at_target} holds; bookings after it")
    after = book(account, run, 200)
    before_restore = holds()
    pgbackrest("check")  # switches and archives the current WAL segment
    sampler = ArchiverSamples()
    sampler.start()

    log("restore 1: banking to T")
    started = time.monotonic()
    compose("stop", "banking-service", "banking-db")
    compose("run", "--rm", "--no-deps", "--entrypoint", "/bin/sh", "banking-db",
            "/etc/freightflow/postgres/restore.sh", "--type=time", f"--target={target}", "--target-action=promote")
    compose("up", "-d", "--wait", "--no-deps", "banking-db")
    restored = holds()
    rolled_back = set(before_restore) - set(restored)

    log(f"restore 2: banking's database crashes as soon as it is up; {len(rolled_back)} holds were rolled back")
    crash_started = crash_and_restore_latest()
    after_crash = holds()
    returned = sorted(rolled_back & set(after_crash))
    result["crash_after_promotion"] = {
        "holds_restored_to_t": len(restored), "holds_rolled_back": len(rolled_back),
        "holds_after_crash_restore": len(after_crash), "rolled_back_holds_returned": len(returned),
        "holds_lost": len(set(restored) - set(after_crash)),
        "restore_seconds": round(time.monotonic() - crash_started, 1)}
    log(f"restore 2: {len(after_crash)} holds after the crash, {len(returned)} of the rolled-back ones back, "
        f"{result['crash_after_promotion']['holds_lost']} lost")

    compose("up", "-d", "--wait", "--no-deps", "banking-service")
    rto = serving_again(started)
    holds_after = int(sql("banking", "SELECT count(*) FROM holds"))
    first = after_restore("pitr")
    again = after_restore("pitr-again")
    result["point_in_time"] = {
        "target": target, "rto_seconds": rto, "holds_at_target": holds_at_target, "holds_after_restore": holds_after,
        "bookings_after_target": len(after), "after_restore": first, "after_restore_again": again,
        **settled_once()}
    log(f"restore 1: RTO {rto} s; holds {holds_after} of {holds_at_target} at T; "
        f"{first.get('reauthorised')} reauthorised, then {again.get('reauthorised')} on a second run")
    # Before the crash: without a backup on the new timeline, restore 2 would replay the one restore 1 left.
    result["point_in_time"]["backup_on_new_timeline_seconds"] = backup_on_current_timeline(started)
    log(f"restore 1: backup on the new timeline {result['point_in_time']['backup_on_new_timeline_seconds']} s "
        f"after the restore began")

    log("restore 3: banking crashes; restored to the latest archived WAL")
    book(account, run, 300)
    before = holds()
    crashed_at = float(sql("banking", "SELECT extract(epoch FROM now())"))
    # What the archive had at the crash: the RPO is the commits after the last segment archived.
    archiver = sql("banking", "SELECT json_build_object('current_wal', pg_walfile_name(pg_current_wal_lsn()), "
                              "'last_archived_wal', last_archived_wal, 'seconds_since_archived', "
                              "round(extract(epoch FROM now() - last_archived_time)::numeric, 1), "
                              "'failed_count', failed_count, 'last_failed_wal', last_failed_wal) "
                              "FROM pg_stat_archiver")
    started = crash_and_restore_latest()
    compose("up", "-d", "--wait", "--no-deps", "banking-service")
    rto = serving_again(started)
    after_latest = holds()
    missing = [created for hold, created in before.items() if hold not in after_latest]
    lost = after_restore("latest")
    result["latest"] = {
        "rto_seconds": rto, "holds_before_crash": len(before), "holds_after_restore": len(after_latest),
        "rpo_holds_lost": len(missing),
        # The age, at the crash, of the oldest commit the restore lost: the window of lost data.
        "rpo_seconds": round(crashed_at - min(missing), 1) if missing else 0.0,
        "archiver_at_crash": json.loads(archiver), "after_restore": lost,
        **settled_once()}
    result["archiver_samples"] = sampler.stop()
    log(f"restore 3: RTO {rto} s; RPO {result['latest']['rpo_holds_lost']} holds, "
        f"{result['latest']['rpo_seconds']} s of commits")

    Path(args.json).write_text(json.dumps(result, indent=2))
    ok = all(result[part]["invariants_hold"] and result[part]["shipments_holding_twice"] == 0
             and result[part]["reauthorisations_pending"] == 0 for part in ("point_in_time", "latest"))
    ok = ok and result["point_in_time"]["holds_after_restore"] == holds_at_target
    ok = ok and result["point_in_time"]["after_restore_again"].get("reauthorised") == 0
    ok = ok and result["point_in_time"]["backup_on_new_timeline_seconds"] is not None
    crash = result["crash_after_promotion"]
    ok = ok and crash["rolled_back_holds_returned"] == 0 and crash["holds_lost"] == 0
    ok = ok and crash["holds_after_crash_restore"] == holds_at_target
    log("drill passed" if ok else "drill FAILED")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
