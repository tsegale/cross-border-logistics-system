"""A section 5 session on staging, start to finish (docs/chaos/cloud-sessions.md, ADR 0066): the bring-up, every
experiment in the order written down before the session, the knee, the backups, the teardown. Nothing waits on a person
between steps; the runner stops only when an invariant audit fails, because what comes after a broken invariant would
measure a broken system. An experiment whose hypothesis does not hold is recorded as failed and the session goes on.

    python scripts/cloud_session.py session-1 --dry-run        # every step and command, in order; nothing is called
    python scripts/cloud_session.py session-1                   # the session; results in session-out/session-1/
    python scripts/cloud_session.py session-1 --from knee       # resume at a step (the bring-up is not repeated)
    python scripts/cloud_session.py session-2 --rerun rds-failover,zone-lost

Run from the owner's machine on main, with: gh (logged in, allowed to dispatch workflows), aws (the owner's credentials,
an EKS access entry: TF_VAR_CLUSTER_ADMIN_ARNS), kubectl, git, python3. The bring-up and the teardown are the
"Staging up" and "Staging teardown" workflows, which the owner approves in GitHub (the staging environments); their
timings go to docs/benchmarks/cloud-up-down.md from the artifacts downloaded into the session's directory.

When the session stops early, staging stays up for the owner to look: the teardown is then started by hand (the
"Staging teardown" workflow), and the scheduled one at 22:00 Windhoek time takes it down if nobody does.
"""
from __future__ import annotations

import os

# Before anything reads them at import (scripts/cluster.py, benchmarks/events_to_email.py): staging through its public
# edge, with kubectl on the cluster.
ZONE = os.environ.get("ZONE", "staging.freightflow.mrparata.codes")
EDGE = f"https://api.{ZONE}"
os.environ.update({"FREIGHTFLOW_TARGET": "remote", "FREIGHTFLOW_CLUSTER": "1", "GATEWAY_URL": EDGE,
                   "KEYCLOAK_URL": EDGE, "KEYCLOAK_WEB_ORIGIN": EDGE})

import argparse  # noqa: E402
import json  # noqa: E402
import shutil  # noqa: E402
import sys  # noqa: E402
import time  # noqa: E402
from dataclasses import dataclass  # noqa: E402
from datetime import datetime, timedelta, timezone  # noqa: E402
from pathlib import Path  # noqa: E402

sys.path.insert(0, str(Path(__file__).resolve().parent))
import chaos  # noqa: E402
import chaos_cloud  # noqa: E402
import cloud_knee  # noqa: E402
from cloud_ops import BACKUP_REGION, ENVIRONMENT, NAME, REGION, REPOSITORY, Ops, log  # noqa: E402

WINDHOEK = timezone(timedelta(hours=2), "Windhoek")  # Namibia keeps UTC+2 all year
BACKUP_DAYS = "7"  # the vaults' lock refuses less (infra/aws/standing, min_retention_days)


@dataclass(frozen=True)
class Step:
    name: str
    what: str
    kind: str  # workflow, backups-start, backups-check, chaos, knee
    box_minutes: int
    optional: bool = False  # session 2's second samples: run while time allows


SESSIONS: dict[str, list[Step]] = {
    "session-1": [
        Step("up", "Staging up (workflow), ending with the smoke test and the audit", "workflow", 90),
        Step("backups-start", "On-demand snapshots of every database, left running", "backups-start", 5),
        Step("keda-scale-up", "KEDA scale-up: 600 events queued, then the consumer resumed", "chaos", 30),
        Step("rollout-under-load", "A rollout under load: logistics, banking, notification in turn", "chaos", 30),
        Step("keycloak-pod-lost", "A Keycloak pod lost", "chaos", 30),
        Step("valkey-primary-lost", "The Valkey primary lost: ElastiCache's test failover", "chaos", 30),
        Step("kafka-broker-lost", "A Kafka broker lost: its pod, then its node", "chaos", 30),
        Step("node-drained-during-rollout", "A node drained during a rollout", "chaos", 30),
        Step("rds-failover", "RDS Multi-AZ failover under load: banking, then logistics", "chaos", 45),
        Step("knee", "The knee on EKS: the in-cluster k6 Job, stepped rates", "knee", 60),
        Step("backups-check", "The snapshots completed, copied to eu-west-1", "backups-check", 15),
        Step("down", "Staging teardown (workflow), ending with the leftover check", "workflow", 60),
    ],
    "session-2": [
        Step("up", "Staging up (workflow): the second bring-up", "workflow", 90),
        Step("backups-start", "On-demand snapshots of every database, left running", "backups-start", 5),
        Step("pitr-restore", "RDS point-in-time restore of banking, 10 minutes back", "chaos", 60),
        Step("zone-lost", "One availability zone lost", "chaos", 90),
        Step("keycloak-pod-lost", "Second sample: a Keycloak pod lost", "chaos", 30, optional=True),
        Step("valkey-primary-lost", "Second sample: the Valkey primary lost", "chaos", 30, optional=True),
        Step("kafka-broker-lost", "Second sample: a Kafka broker lost", "chaos", 30, optional=True),
        Step("node-drained-during-rollout", "Second sample: a node drained during a rollout", "chaos", 30,
             optional=True),
        Step("rds-failover", "Second sample: RDS Multi-AZ failover", "chaos", 45, optional=True),
        Step("backups-check", "The snapshots completed, copied to eu-west-1", "backups-check", 15),
        Step("down", "Staging teardown (workflow), the second sample", "workflow", 60),
    ],
}
WORKFLOWS = {"up": "staging-up.yml", "down": "staging-teardown.yml"}


class Session:
    def __init__(self, name: str, ops: Ops, out: Path, stop_at: str) -> None:
        self.name, self.ops, self.out, self.stop_at = name, ops, out, stop_at
        self.connected = False
        self.account = ""
        self.run = str(int(time.time()))
        self.rows: list[dict] = []

    # ---- the session's own pieces ----

    def workflow(self, step: Step) -> dict:
        """Dispatches the workflow on main, waits for it (the owner approves it in GitHub), keeps its artifact."""
        ops = self.ops
        workflow = WORKFLOWS[step.name]
        if step.name == "down" and not ops.dry_run:
            (REPOSITORY / "secrets" / "keycloak.env").unlink(missing_ok=True)
        dispatched = datetime.now(timezone.utc)
        ops.sh(["gh", "workflow", "run", workflow, "--ref", "main"])
        run_id = ""
        for _ in range(60):
            runs = json.loads(ops.sh(["gh", "run", "list", "--workflow", workflow, "--branch", "main", "--event",
                                      "workflow_dispatch", "--limit", "1", "--json", "databaseId,createdAt"],
                                     dry='[{"databaseId": 1, "createdAt": "2099-01-01T00:00:00Z"}]') or "[]")
            if runs and datetime.fromisoformat(runs[0]["createdAt"].replace("Z", "+00:00")) >= dispatched:
                run_id = str(runs[0]["databaseId"])
                break
            time.sleep(5)
        if not run_id:
            raise RuntimeError(f"{workflow}: the dispatched run did not appear")
        environment = "staging" if step.name == "up" else "staging-teardown"
        log(f"{workflow}: run {run_id}; approve it in GitHub (environment {environment})")
        watched = ops.sh(["gh", "run", "watch", run_id, "--exit-status", "--interval", "30"], check=False,
                         timeout=4 * 3600)
        target = self.out / step.name
        ops.sh(["gh", "run", "download", run_id, "-n", "session-out", "-D", str(target)], check=False)
        conclusion = ops.sh(["gh", "run", "view", run_id, "--json", "conclusion", "--jq", ".conclusion"],
                            dry="success").strip()
        if conclusion != "success":
            raise RuntimeError(f"{workflow} run {run_id} ended {conclusion}: {watched[-400:]}")
        return {"run": run_id, "conclusion": conclusion, "artifact": str(target)}

    def connect(self) -> None:
        """After the bring-up: main's new addresses, kubectl on the cluster, the realm's logins for the personas, the
        root's sync off and the gateway's limits raised for the session (cloud_ops)."""
        if self.connected:
            return
        ops = self.ops
        log("connecting to staging")
        ops.sh(["git", "-C", str(REPOSITORY), "pull", "--ff-only", "-q", "origin", "main"])
        ops.sh(["aws", "eks", "update-kubeconfig", "--region", REGION, "--name", NAME])
        realm = ops.aws("secretsmanager", "get-secret-value", "--secret-id", f"freightflow/{ENVIRONMENT}/keycloak/realm",
                        dry={"SecretString": "{}"})
        if not ops.dry_run:
            secrets = REPOSITORY / "secrets"
            secrets.mkdir(exist_ok=True)
            env = secrets / "keycloak.env"
            env.write_text("".join(f"{k}={v}\n" for k, v in sorted(json.loads(realm["SecretString"]).items())),
                           encoding="utf-8")
            env.chmod(0o600)
        ops.root_paused()
        ops.gateway_limits_raised()
        if not ops.dry_run:
            _, self.account = chaos.harness.setup(self.run)
        self.connected = True

    def account_id(self) -> str:
        return self.ops.aws("sts", "get-caller-identity", dry={"Account": "000000000000"})["Account"]

    def backups_start(self) -> dict:
        ops = self.ops
        account = self.account_id()
        instances = [i for i in ops.aws("rds", "describe-db-instances", dry={"DBInstances": [
            {"DBInstanceIdentifier": f"{NAME}-{db}", "DBInstanceArn": f"arn:aws:rds:{REGION}:000000000000:db:{NAME}-{db}"}
            for db in ("banking", "logistics", "notification", "keycloak")]})["DBInstances"]
            if i["DBInstanceIdentifier"].startswith(f"{NAME}-") and not i["DBInstanceIdentifier"].endswith("-restored")]
        jobs = {}
        for instance in instances:
            started = ops.aws("backup", "start-backup-job", "--backup-vault-name", f"{NAME}-primary",
                              "--resource-arn", instance["DBInstanceArn"],
                              "--iam-role-arn", f"arn:aws:iam::{account}:role/{NAME}-backup",
                              "--idempotency-token", f"{self.name}-{self.run}-{instance['DBInstanceIdentifier']}",
                              "--lifecycle", f"DeleteAfterDays={BACKUP_DAYS}",
                              dry={"BackupJobId": f"job-{instance['DBInstanceIdentifier']}"})
            jobs[instance["DBInstanceIdentifier"]] = started["BackupJobId"]
        if not ops.dry_run:
            (self.out / "backup-jobs.json").write_text(json.dumps(jobs, indent=2), encoding="utf-8")
        return {"backup_jobs": jobs}

    def backups_check(self) -> dict:
        ops = self.ops
        account = self.account_id()
        path = self.out / "backup-jobs.json"
        jobs = json.loads(path.read_text()) if path.exists() else {"<database>": "<job>"}
        results = {}
        for database, job in jobs.items():
            describe = lambda: ops.aws("backup", "describe-backup-job", "--backup-job-id", job,  # noqa: E731
                                       dry={"State": "COMPLETED", "RecoveryPointArn": "arn:recovery-point",
                                            "CreationDate": "2026-12-09T08:05:00+00:00",
                                            "CompletionDate": "2026-12-09T08:25:00+00:00"})
            ops.wait(f"the snapshot of {database} completed",
                     lambda: describe()["State"] in ("COMPLETED", "FAILED", "ABORTED", "EXPIRED"), 7200, every=30)
            backup = describe()
            result = {"backup_state": backup["State"], "backup_minutes": minutes(backup)}
            if backup["State"] == "COMPLETED":
                copy = ops.aws("backup", "start-copy-job", "--recovery-point-arn", backup["RecoveryPointArn"],
                               "--source-backup-vault-name", f"{NAME}-primary",
                               "--destination-backup-vault-arn",
                               f"arn:aws:backup:{BACKUP_REGION}:{account}:backup-vault:{NAME}-copy",
                               "--iam-role-arn", f"arn:aws:iam::{account}:role/{NAME}-backup",
                               "--lifecycle", f"DeleteAfterDays={BACKUP_DAYS}", dry={"CopyJobId": "copy-job"})
                described = lambda: ops.aws("backup", "describe-copy-job", "--copy-job-id",  # noqa: E731
                                            copy["CopyJobId"], dry={"CopyJob": {
                                                "State": "COMPLETED", "CreationDate": "2026-12-09T15:00:00+00:00",
                                                "CompletionDate": "2026-12-09T15:12:00+00:00"}})["CopyJob"]
                ops.wait(f"the copy of {database} to {BACKUP_REGION} completed",
                         lambda: described()["State"] in ("COMPLETED", "FAILED"), 7200, every=30)
                done = described()
                result.update(copy_state=done["State"], copy_minutes=minutes(done))
            results[database] = result
        return {"backups": results,
                "all_completed": all(r.get("copy_state") == "COMPLETED" for r in results.values())}

    def chaos(self, step: Step) -> dict:
        if self.ops.dry_run:
            chaos.dry_run([step.name], "staging")
            return {}
        result = chaos.experiment(step.name, self.account, self.run, "staging", self.ops)
        (self.out / f"{step.name}.json").write_text(json.dumps(result, indent=2), encoding="utf-8")
        return result

    def knee(self) -> dict:
        return cloud_knee.run_knee(self.ops, self.out / "knee", cloud_knee.RATES, "2m", 32, "2", warmup=True)

    # ---- the order ----

    def past_stop(self) -> bool:
        hour, minute = (int(part) for part in self.stop_at.split(":"))
        now = datetime.now(WINDHOEK)
        return (now.hour, now.minute) >= (hour, minute)

    def record(self, number: int, step: Step, started: datetime, outcome: str, detail: dict) -> None:
        minutes_taken = round((datetime.now(WINDHOEK) - started).total_seconds() / 60)
        self.rows.append({"number": number, "step": step.name, "what": step.what, "box": step.box_minutes,
                          "started": f"{started:%H:%M}", "minutes": minutes_taken, "outcome": outcome})
        if not self.ops.dry_run:
            (self.out / f"{number:02d}-{step.name}.json").write_text(
                json.dumps({**self.rows[-1], "detail": detail}, indent=2, default=str), encoding="utf-8")
            self.summary()

    def summary(self) -> None:
        lines = [f"# {self.name}, {datetime.now(WINDHOEK):%Y-%m-%d} (Windhoek time)", "",
                 "| # | Step | Box (min) | Started | Took (min) | Outcome |", "| ---: | --- | ---: | --- | ---: | --- |"]
        lines += [f"| {r['number']} | {r['what']} | {r['box']} | {r['started']} | {r['minutes']} | {r['outcome']} |"
                  for r in self.rows]
        (self.out / "summary.md").write_text("\n".join(lines) + "\n", encoding="utf-8")

    def run_steps(self, steps: list[Step], start: int) -> int:
        for number, step in enumerate(steps):
            if number < start:
                continue
            if step.optional and not self.ops.dry_run and self.past_stop():
                log(f"{step.name}: skipped, past {self.stop_at}")
                self.rows.append({"number": number, "step": step.name, "what": step.what, "box": step.box_minutes,
                                  "started": "", "minutes": 0, "outcome": f"skipped: past {self.stop_at}"})
                continue
            print(f"\n== {number} {step.name}: {step.what} (box {step.box_minutes} min)", flush=True)
            started = datetime.now(WINDHOEK)
            try:
                if step.kind != "workflow" or step.name == "down":
                    if step.name != "down":
                        self.connect()
                detail = {"workflow": self.workflow, "backups-start": lambda _: self.backups_start(),
                          "backups-check": lambda _: self.backups_check(), "chaos": self.chaos,
                          "knee": lambda _: self.knee()}[step.kind](step)
            except Exception as error:  # noqa: BLE001 a step that fails is recorded; only a broken audit stops
                log(f"{step.name}: FAILED: {error}")
                self.record(number, step, started, f"failed: {str(error)[:120]}", {"error": str(error)})
                if step.kind == "workflow":
                    log("a workflow failed: the session stops; see its run in GitHub")
                    return 1
                continue
            outcome = verdict(step, detail)
            self.record(number, step, started, outcome, detail)
            if detail.get("invariants_hold") is False:
                log(f"{step.name}: the invariant audit FAILED. The session stops here with staging up, for a look; "
                    "run the 'Staging teardown' workflow when done (22:00 Windhoek time at the latest, scheduled).")
                return 1
        return 0


def minutes(job: dict) -> float | None:
    if not (job.get("CreationDate") and job.get("CompletionDate")):
        return None
    parse = lambda value: datetime.fromisoformat(str(value).replace("Z", "+00:00"))  # noqa: E731
    return round((parse(job["CompletionDate"]) - parse(job["CreationDate"])).total_seconds() / 60, 1)


def verdict(step: Step, detail: dict) -> str:
    if step.kind == "chaos" and detail:
        settled = not detail["settled"]["unsettled"]
        return (f"audit {'passed' if detail['invariants_hold'] else 'FAILED'}, "
                f"{'every booking settled' if settled else str(len(detail['settled']['unsettled'])) + ' unsettled'}, "
                f"recovered after {detail['recovered_seconds_after_fault']} s")
    if step.kind == "knee" and detail.get("rates"):
        return f"rates {detail['rates'][0]} to {detail['rates'][-1]}; see knee/knee.md"
    if step.kind == "backups-check":
        return "every snapshot and copy completed" if detail.get("all_completed") else "NOT all completed"
    if step.kind == "workflow":
        return f"run {detail.get('run')}: {detail.get('conclusion')}"
    return "done"


def preflight(ops: Ops) -> None:
    if ops.dry_run:
        return
    missing = [tool for tool in ("gh", "aws", "kubectl", "git") if not shutil.which(tool)]
    if missing:
        raise SystemExit(f"cloud_session: not on the PATH: {', '.join(missing)}")
    branch = ops.sh(["git", "-C", str(REPOSITORY), "rev-parse", "--abbrev-ref", "HEAD"]).strip()
    if branch != "main" or ops.sh(["git", "-C", str(REPOSITORY), "status", "--porcelain"]).strip():
        raise SystemExit("cloud_session: run from a clean main: the bring-up pushes staging's addresses to it")
    ops.sh(["gh", "auth", "status"])
    ops.aws("sts", "get-caller-identity")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("session", choices=list(SESSIONS))
    parser.add_argument("--out", help="default: session-out/<session>")
    parser.add_argument("--from", dest="start", help="resume at this step's name")
    parser.add_argument("--rerun", default="", help="session 2: experiments that failed in session 1, run again "
                                                    "among the second samples (comma-separated)")
    parser.add_argument("--stop-at", default="19:00", help="Windhoek time after which optional steps are skipped, so "
                                                           "the teardown starts by 20:00 (default 19:00)")
    parser.add_argument("--dry-run", action="store_true", help="print every step and command; call nothing")
    args = parser.parse_args()
    steps = list(SESSIONS[args.session])
    for name in [n for n in args.rerun.split(",") if n]:
        if name not in chaos_cloud.EXPERIMENTS:
            parser.error(f"--rerun {name}: not an experiment")
        if args.session == "session-2" and name not in [s.name for s in steps]:
            index = next(i for i, s in enumerate(steps) if s.name == "backups-check")
            steps.insert(index, Step(name, f"Rerun from session 1: {name}", "chaos", 30, optional=True))
    names = [step.name for step in steps]
    start = names.index(args.start) if args.start else 0
    if args.start and args.start not in names:
        parser.error(f"--from {args.start}: one of {', '.join(names)}")
    out = Path(args.out or REPOSITORY / "session-out" / args.session)
    if not args.dry_run:
        out.mkdir(parents=True, exist_ok=True)
    ops = Ops("staging", dry_run=args.dry_run)
    preflight(ops)
    total = sum(step.box_minutes for step in steps[start:])
    log(f"{args.session}: {len(steps) - start} steps, about {total / 60:.1f} hours of boxes; results in {out}")
    session = Session(args.session, ops, out, args.stop_at)
    try:
        code = session.run_steps(steps, start)
    finally:
        # The personas' passwords leave the machine with the session; a resumed one fetches them again.
        if not args.dry_run:
            (REPOSITORY / "secrets" / "keycloak.env").unlink(missing_ok=True)
    if args.dry_run:
        print(f"\ndry run: {args.session}, {len(steps) - start} steps, {len(ops.commands)} commands besides the "
              f"experiments' own; none run")
    else:
        session.summary()
        print((out / "summary.md").read_text(encoding="utf-8"))
    sys.exit(code)


if __name__ == "__main__":
    main()
