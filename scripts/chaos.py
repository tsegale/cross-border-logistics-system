"""Chaos experiments against the running stack (docs/chaos, ADR 0045).

Each experiment states a hypothesis, measures the steady state (a customer booking a shipment every second through
the gateway), applies one fault, removes it, and checks:
- how many bookings the fault cost, and how long the service took to come back;
- that every booking the gateway accepted settled: booked and paid, or refused with a reason, never stuck;
- the invariant auditor's verdict (scripts/audit_invariants.py).

    docker compose -f docker-compose.yml -f infra/chaos/compose.chaos.yml up -d --wait
    python scripts/chaos.py kill-banking --json chaos/kill-banking.json
    python scripts/chaos.py all --out chaos

Experiments: kill-banking, kill-kafka, partition-banking, slow-banking-db, keycloak-down, redis-down, clock-skew,
certificate-expiry. Needs the chaos overlay for partition-banking and slow-banking-db.

On Kubernetes (Phase 8, docs/chaos/cloud-sessions.md) the same steady state, recovery, settling and auditor around the
faults of scripts/chaos_cloud.py: keda-scale-up, rollout-under-load, keycloak-pod-lost, valkey-primary-lost,
kafka-broker-lost, node-drained-during-rollout, rds-failover, zone-lost, pitr-restore.

    FREIGHTFLOW_TARGET=kubernetes python scripts/chaos.py --target kind keycloak-pod-lost --out chaos
    export FREIGHTFLOW_TARGET=remote FREIGHTFLOW_CLUSTER=1 GATEWAY_URL=https://api.<zone> KEYCLOAK_URL=https://api.<zone>
    python scripts/chaos.py --target staging rds-failover --out chaos
    python scripts/chaos.py --target staging --dry-run all     # every command, in order; nothing is called

kind runs the pod and node faults; the AWS faults (valkey-primary-lost, rds-failover, zone-lost) only in a dry run.
On staging the steady state books through the public edge (WAF, the load balancer), 1 a second.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import threading
import time
import urllib.error
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path

REPOSITORY = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPOSITORY / "benchmarks"))
sys.path.insert(0, str(REPOSITORY / "scripts"))
import chaos_cloud  # noqa: E402
import cluster  # noqa: E402
import events_to_email as harness  # noqa: E402
from cloud_ops import Ops  # noqa: E402

COMPOSE = ["docker", "compose", "--project-directory", str(REPOSITORY),
           "-f", str(REPOSITORY / "docker-compose.yml"), "-f", str(REPOSITORY / "infra/chaos/compose.chaos.yml")]
BASELINE_SECONDS = 30
# Section 5 (docs/chaos/cloud-sessions.md): 60 s of steady state before a fault on Kubernetes.
CLOUD_BASELINE_SECONDS = 60
# FREIGHTFLOW_TARGET each --target needs (scripts/cluster.py).
TARGETS = {"compose": "compose", "kind": "kubernetes", "staging": "remote"}
RECOVERED_AFTER = 5   # consecutive successful bookings
RECOVERY_TIMEOUT = 600
SETTLE_TIMEOUT = 420


def log(message: str) -> None:
    print(f"{datetime.now(timezone.utc):%H:%M:%S} {message}", flush=True)


def compose(*args: str, env: dict | None = None, check: bool = True) -> str:
    result = subprocess.run([*COMPOSE, *args], capture_output=True, text=True, timeout=900,
                            env={**os.environ, **(env or {})})
    if check and result.returncode != 0:
        raise RuntimeError(f"compose {' '.join(args)}: {(result.stderr + result.stdout).strip()[-500:]}")
    return result.stdout


def toxiproxy(*args: str) -> str:
    return compose("exec", "-T", "toxiproxy", "/toxiproxy-cli", *args)


@dataclass
class Attempt:
    at: float
    ok: bool
    seconds: float
    tracking: str | None = None
    error: str | None = None


def refusal(error: BaseException) -> str:
    """Why a booking failed: the status and the problem's type (docs/problems.md), since a 503 alone does not say whether
    the gateway, its rate limiter, the issuer or a database refused."""
    if not isinstance(error, urllib.error.HTTPError):
        return type(error).__name__
    try:
        problem = str(json.loads(error.read())["type"]).rsplit("/", 1)[-1]
    except (OSError, ValueError, KeyError, TypeError):  # no body, or not a problem document
        problem = error.reason
    return f"{error.code} {problem}"


@dataclass(eq=False)  # a thread is kept in a WeakSet, so it must stay hashable
class Traffic(threading.Thread):
    """A customer booking a shipment every second, as the steady state."""
    account: str
    # Not "run": a field of that name would replace Thread.run, and the thread would never book anything.
    tag: str
    attempts: list[Attempt] = field(default_factory=list)

    def __post_init__(self) -> None:
        super().__init__(daemon=True)
        self.halt = threading.Event()

    def run(self) -> None:  # noqa: D401 threading's own method
        number = 0
        while not self.halt.is_set():
            number += 1
            started = time.monotonic()
            try:
                tracking, _ = harness.book(self.account, f"chaos-{self.tag}", number)
                self.attempts.append(Attempt(time.time(), True, time.monotonic() - started, tracking))
            # SystemExit too: keycloak_token raises it when Keycloak refuses, and the thread must outlive that.
            except (Exception, SystemExit) as error:  # noqa: BLE001 every failure is counted with its reason
                reason = refusal(error)
                harness.TOKENS.forget("customer-hanseatic-imports")
                self.attempts.append(Attempt(time.time(), False, time.monotonic() - started, error=reason))
            self.halt.wait(max(0.0, 1.0 - (time.monotonic() - started)))

    def window(self, start: float, end: float) -> dict:
        inside = [a for a in self.attempts if start <= a.at < end]
        ok = [a for a in inside if a.ok]
        seconds = sorted(a.seconds for a in ok)
        errors: dict[str, int] = {}
        for attempt in inside:
            if not attempt.ok:
                errors[attempt.error] = errors.get(attempt.error, 0) + 1
        # A blocked attempt is one attempt however long it waits, so the success rate alone can hide an outage: the
        # longest stretch of the window with no booking completed is the customer's view of it.
        completed = [start, *sorted(a.at for a in ok), end]
        return {"attempts": len(inside), "succeeded": len(ok),
                "success_rate": round(len(ok) / len(inside), 3) if inside else None,
                "p95_seconds": round(harness.percentile(seconds, 95), 3) if seconds else None,
                "longest_without_a_booking_seconds": round(max(b - a for a, b in zip(completed, completed[1:]))),
                "errors": errors}

    def recovered_at(self, after: float) -> float | None:
        streak = 0
        for attempt in self.attempts:
            if attempt.at < after:
                continue
            streak = streak + 1 if attempt.ok else 0
            if streak == RECOVERED_AFTER:
                return attempt.at
        return None


# ---- the faults: each returns a note, and leaves the stack whole when it returns ----

def kill_banking(seconds: int = 30) -> str:
    compose("kill", "-s", "SIGKILL", "banking-service")
    time.sleep(seconds)
    compose("up", "-d", "--wait", "--no-deps", "banking-service")
    return f"banking-service killed (SIGKILL) for {seconds} s, then started"


def kill_kafka(seconds: int = 30, account: str = "", run: str = "") -> str:
    # A burst of bookings while the broker is gone: 40 at 4 per second, beside the steady customer.
    burst = threading.Thread(target=lambda: harness.steady(account, f"burst-{run}", 4.0, 10, 100_000), daemon=True)
    compose("kill", "-s", "SIGKILL", "kafka")
    burst.start()
    time.sleep(seconds)
    compose("up", "-d", "--wait", "--no-deps", "kafka")
    burst.join(timeout=120)
    return f"kafka killed (SIGKILL) for {seconds} s during a burst of 40 bookings, then started"


def partition_banking(seconds: int = 60) -> str:
    toxiproxy("toggle", "banking")
    time.sleep(seconds)
    toxiproxy("toggle", "banking")
    return f"logistics cut off from banking for {seconds} s (Toxiproxy), banking up for everyone else"


def slow_banking_db(seconds: int = 60, latency_ms: int = 300) -> str:
    toxiproxy("toxic", "add", "-n", "slow", "-t", "latency", "-a", f"latency={latency_ms}", "banking-db")
    time.sleep(seconds)
    toxiproxy("toxic", "remove", "-n", "slow", "banking-db")
    return f"{latency_ms} ms added to every packet between banking and its database for {seconds} s"


def keycloak_down(seconds: int = 420) -> str:
    compose("stop", "keycloak")
    time.sleep(seconds)
    compose("up", "-d", "--wait", "--no-deps", "keycloak")
    return f"Keycloak stopped for {seconds} s, past the 300 s access token lifetime"


def redis_down(seconds: int = 60) -> str:
    compose("stop", "redis")
    time.sleep(seconds)
    compose("up", "-d", "--wait", "--no-deps", "redis")
    return f"Redis stopped for {seconds} s"


def clock_skew(seconds: int = 90, offset: str = "120s") -> str:
    compose("up", "-d", "--wait", "--no-deps", "banking-service", env={"BANKING_CLOCK_OFFSET": offset})
    time.sleep(seconds)
    compose("up", "-d", "--wait", "--no-deps", "banking-service", env={"BANKING_CLOCK_OFFSET": "0s"})
    return f"banking-service's clock {offset} ahead for {seconds} s (beyond its 30 s token tolerance), then restored"


def certificate_expiry(lifetime: str = "6m") -> str:
    # step-ca's provisioners issue nothing shorter than 5 minutes (minTLSCertDuration's default).
    compose("exec", "-T", "-e", f"CERT_LIFETIME={lifetime}", "cert-agent", "sh", "/etc/freightflow/tls/agent.sh",
            "issue", "banking-service")
    compose("stop", "ca")
    # Past its expiry, with no CA to renew it: callers must refuse the expired certificate.
    time.sleep(450)
    # TLS checks a certificate when a connection is opened. A new one, from logistics with its own certificate:
    handshake = subprocess.run([*COMPOSE, "exec", "-T", "logistics-service", "curl", "-sS", "-o", "/dev/null",
                                "-w", "%{http_code}", "--cacert", "/tls/ca.pem", "--cert", "/tls/cert.pem",
                                "--key", "/tls/key.pem", "https://banking-service:8081/actuator/health"],
                               capture_output=True, text=True, timeout=60)
    refused = handshake.returncode != 0
    seen = (handshake.stderr.strip() or f"HTTP {handshake.stdout.strip()}")[-200:]
    compose("up", "-d", "--wait", "--no-deps", "ca")
    compose("exec", "-T", "cert-agent", "sh", "/etc/freightflow/tls/agent.sh", "renew-all")
    return (f"banking-service given a {lifetime} certificate, the CA stopped until it had expired, then started; "
            f"a new connection to banking after the expiry was {'refused' if refused else 'accepted'} ({seen})")


EXPERIMENTS = {
    "kill-banking": (kill_banking, "Bookings keep being accepted while banking is gone; their holds are made once "
                                   "banking is back, none twice, and the ledger reconciles."),
    "kill-kafka": (kill_kafka, "Bookings keep being accepted with the broker gone; events wait in the outboxes and "
                               "are published once it is back, in order per aggregate."),
    "partition-banking": (partition_banking, "With logistics cut off from banking, bookings are accepted and wait "
                                             "for payment; after the partition every one is paid once."),
    "slow-banking-db": (slow_banking_db, "A slow banking database slows payments but loses none, and bookings at "
                                         "the edge are not refused for it."),
    "keycloak-down": (keycloak_down, "Without Keycloak no new token can be had: requests fail with 401 once tokens "
                                     "expire, nothing half-done remains, and everything resumes when it is back."),
    "redis-down": (redis_down, "Without Redis the money routes, bookings included, fail closed with 503: no request "
                               "goes unbudgeted, and nothing else is affected."),
    "clock-skew": (clock_skew, "A banking clock beyond the token tolerance refuses tokens (401), so payments wait; "
                               "no money moves on a wrong time, and all settle when the clock is right."),
    "certificate-expiry": (certificate_expiry, "An expired certificate is refused by every caller, the alert fires, "
                                               "and renewal after the CA returns restores the service."),
}


def settle(bookings: list[str]) -> dict:
    """Waits until every accepted booking is booked or refused for a reason; returns the statuses."""
    deadline = time.monotonic() + SETTLE_TIMEOUT
    statuses: dict[str, str] = {}
    while True:
        for tracking in bookings:
            if statuses.get(tracking) in (None, "AWAITING_PAYMENT"):
                try:
                    statuses[tracking] = harness.call("customer-hanseatic-imports", "GET",
                                                      f"/api/v1/shipments/track/{tracking}")["status"]
                except Exception:  # noqa: BLE001 asked again on the next round
                    harness.TOKENS.forget("customer-hanseatic-imports")
        waiting = [t for t in bookings if statuses.get(t) in (None, "AWAITING_PAYMENT")]
        if not waiting or time.monotonic() > deadline:
            break
        time.sleep(10)
    counts: dict[str, int] = {}
    for status in statuses.values():
        counts[status] = counts.get(status, 0) + 1
    return {"statuses": counts, "unsettled": [t for t in bookings if statuses.get(t) in (None, "AWAITING_PAYMENT")]}


def audit() -> dict:
    out = REPOSITORY / "chaos-audit.json"
    result = subprocess.run([sys.executable, str(REPOSITORY / "scripts" / "audit_invariants.py"), "--json", str(out)],
                            capture_output=True, text=True, timeout=900)
    print(result.stdout[-3000:], flush=True)
    verdict = json.loads(out.read_text()) if out.exists() else {"holds": False, "error": result.stderr[-2000:]}
    out.unlink(missing_ok=True)
    return verdict


class Waiting(threading.Thread):
    """How many bookings wait for their payment, every 5 s, read from logistics' database: the fault's effect on the
    payment path, which the customer's booking (accepted before banking is asked) does not show."""

    def __init__(self) -> None:
        super().__init__(daemon=True)
        self.samples: list[tuple[float, int]] = []
        self.halt = threading.Event()

    def run(self) -> None:  # noqa: D401 threading's own method
        while not self.halt.is_set():
            try:
                count = cluster.count("logistics", "SELECT count(*) FROM shipments WHERE status = 'AWAITING_PAYMENT'")
                self.samples.append((time.time(), count))
            except (RuntimeError, ValueError, subprocess.TimeoutExpired) as error:
                log(f"waiting: {error}")
            self.halt.wait(5)

    def peak(self, start: float, end: float) -> int | None:
        counts = [count for at, count in self.samples if start <= at < end]
        return max(counts) if counts else None


def experiment(name: str, account: str, run: str, target: str = "compose", ops: Ops | None = None) -> dict:
    if target == "compose":
        fault, hypothesis = EXPERIMENTS[name]
        baseline = BASELINE_SECONDS

        def apply() -> dict:
            note = fault(account=account, run=run) if name == "kill-kafka" else fault()
            return {"note": note}
    else:
        _, hypothesis, _ = chaos_cloud.EXPERIMENTS[name]
        baseline = CLOUD_BASELINE_SECONDS

        def apply() -> dict:
            return chaos_cloud.call(name, chaos_cloud.Fault(ops, account, run))
    log(f"{name}: {hypothesis}")
    traffic = Traffic(account, f"{run}-{name}")
    traffic.start()
    waiting = Waiting()
    waiting.start()
    time.sleep(baseline)
    fault_start = time.time()
    try:
        measured = apply()
    except Exception as error:  # noqa: BLE001 a fault that fails half way is a result, recorded
        log(f"{name}: the fault failed: {error}")
        measured = {"note": f"the fault failed: {error}", "fault_error": str(error)}
    note = measured.pop("note")
    fault_end = time.time()
    log(f"{name}: {note}")
    deadline = time.time() + RECOVERY_TIMEOUT
    while traffic.recovered_at(fault_end) is None and time.time() < deadline:
        time.sleep(5)
    recovered = traffic.recovered_at(fault_end)
    time.sleep(10)
    traffic.halt.set()
    traffic.join(timeout=60)
    waiting.halt.set()
    end = time.time()
    booked = [a.tracking for a in traffic.attempts if a.ok]
    settled = settle(booked)
    verdict = audit()
    result = {
        "experiment": name, "target": target, "hypothesis": hypothesis, "fault": note,
        "steady_state": traffic.window(fault_start - baseline, fault_start),
        "during_fault": traffic.window(fault_start, fault_end),
        "after_fault": traffic.window(fault_end, end),
        "fault_seconds": round(fault_end - fault_start),
        "recovered_seconds_after_fault": round(recovered - fault_end) if recovered else None,
        # Peak bookings waiting for payment: the steady state's, then the fault's.
        "awaiting_payment_peak": {"steady_state": waiting.peak(fault_start - baseline, fault_start),
                                  "during_fault": waiting.peak(fault_start, fault_end),
                                  "after_fault": waiting.peak(fault_end, end)},
        # What the fault measured beyond the steady state: failovers, replicas, the in-cluster load's failures.
        "measured": measured,
        "settled": settled,
        "invariants_hold": verdict.get("holds"),
        "audit": verdict,
        # Every attempt, seconds from the fault's start to its completion: what a window's totals summarise.
        "attempts": [{"completed": round(a.at - fault_start, 1), "seconds": round(a.seconds, 2), "ok": a.ok,
                      **({"error": a.error} if a.error else {})} for a in traffic.attempts],
    }
    log(f"{name}: recovered after {result['recovered_seconds_after_fault']} s; settled {settled['statuses']}; "
        f"invariants {'hold' if verdict.get('holds') else 'BROKEN'}")
    return result


def dry_run(names: list[str], target: str) -> None:
    """Every experiment's plan and every command its fault would run, in order; nothing is called."""
    ops = Ops(target, dry_run=True)
    for name in names:
        _, hypothesis, where = chaos_cloud.EXPERIMENTS[name]
        print(f"== {name} ({'runs' if target in where else 'dry run only'} on {target})")
        print(f"   hypothesis: {hypothesis}")
        print(f"   steady state: 1 booking a second through the gateway, {CLOUD_BASELINE_SECONDS} s before the fault")
        chaos_cloud.call(name, chaos_cloud.Fault(ops, "<account>", "dryrun"))
        print(f"   then: until {RECOVERED_AFTER} bookings in a row succeed, every booking settled within "
              f"{SETTLE_TIMEOUT // 60} minutes, and scripts/audit_invariants.py", flush=True)
    print(f"dry run: {len(names)} experiment(s), {len(ops.commands)} commands, none run")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("experiment", choices=[*EXPERIMENTS, *chaos_cloud.EXPERIMENTS, "all"])
    parser.add_argument("--target", choices=list(TARGETS), default="compose")
    parser.add_argument("--dry-run", action="store_true", help="kind, staging: print every command; call nothing")
    parser.add_argument("--json", help="one experiment's result")
    parser.add_argument("--out", default="chaos", help="with all: a directory, one file per experiment")
    args = parser.parse_args()
    catalogue = EXPERIMENTS if args.target == "compose" else chaos_cloud.EXPERIMENTS
    if args.experiment != "all" and args.experiment not in catalogue:
        parser.error(f"{args.experiment} is not an experiment on {args.target}")
    names = list(catalogue) if args.experiment == "all" else [args.experiment]
    if args.dry_run:
        if args.target == "compose":
            parser.error("--dry-run is for kind and staging")
        dry_run(names, args.target)
        return
    if cluster.TARGET != TARGETS[args.target] or (args.target == "staging" and not cluster.has_cluster()):
        parser.error(f"--target {args.target} needs FREIGHTFLOW_TARGET={TARGETS[args.target]}"
                     + (" and FREIGHTFLOW_CLUSTER=1 with kubectl on the cluster" if args.target == "staging" else ""))
    if args.target == "kind":
        if args.experiment == "all":
            names = [name for name in names if "kind" in chaos_cloud.EXPERIMENTS[name][2]]
    ops = None if args.target == "compose" else Ops(args.target)
    if ops and args.target == "staging":
        ops.root_paused()
    run = str(int(time.time()))
    _, account = harness.setup(run)
    failed = []
    for name in names:
        result = experiment(name, account, run, args.target, ops)
        target = Path(args.json) if args.json and len(names) == 1 else Path(args.out) / f"{name}.json"
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(json.dumps(result, indent=2))
        if not result["invariants_hold"] or result["settled"]["unsettled"]:
            failed.append(name)
    log("every experiment ended with the invariants holding and every booking settled" if not failed
        else f"failed: {failed}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
