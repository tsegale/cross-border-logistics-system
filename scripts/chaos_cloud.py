"""The faults of section 5 on Kubernetes and AWS (docs/chaos/cloud-sessions.md), for scripts/chaos.py --target.

Each fault takes a `Fault` context (cloud_ops.Ops, the run's account and tag) and returns what it did and what it
measured beyond the steady state's windows; chaos.py runs the steady state around it, waits for recovery, settles every
booking and runs the invariant auditor, as on the laptop. Each leaves the system whole when it returns, also when it
fails half way (a `finally` puts back what it changed: a cordon, a network ACL, a paused autoscaler).

Where each runs: `kind` (deploy/kind/up.sh) has the pod and node faults; the AWS faults (ElastiCache, RDS, a zone's
network) exist only on staging, and on kind only their dry run is checked.
"""
from __future__ import annotations

import json
import sys
import tempfile
import threading
import time
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Callable

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "benchmarks"))
import cluster  # noqa: E402
from cloud_knee import Knee  # noqa: E402
from cloud_ops import NAME, NAMESPACE, REGION, Ops, log  # noqa: E402

SERVICES = ["logistics-service", "banking-service", "notification-service"]
VALKEY_GROUP = f"{NAME}-valkey"
OUTBOX_AGE = ("SELECT coalesce(round(extract(epoch FROM now() - min(occurred_at)))::int, 0) FROM event_outbox "
              "WHERE published_at IS NULL")


@dataclass
class Fault:
    ops: Ops
    account: str
    run: str
    # Extra series a fault samples while it runs: name -> [(seconds since the fault started, value)].
    series: dict[str, list[tuple[float, float]]] = field(default_factory=dict)


class Sampler(threading.Thread):
    """Samples `read()` every `every` seconds into fault.series[name] until stopped; a failed read is skipped."""

    def __init__(self, fault: Fault, name: str, read: Callable[[], float], every: float = 5) -> None:
        super().__init__(daemon=True)
        self.fault, self.name, self.read, self.every = fault, name, read, every
        self.started = time.monotonic()
        self.halt = threading.Event()
        fault.series[name] = []

    def run(self) -> None:  # noqa: D401 threading's own method
        while not self.halt.is_set():
            try:
                self.fault.series[self.name].append((round(time.monotonic() - self.started, 1), float(self.read())))
            except Exception as error:  # noqa: BLE001 a missed sample is a gap in the series, logged
                log(f"{self.name}: {error}")
            self.halt.wait(self.every)

    def __enter__(self) -> "Sampler":
        if not self.fault.ops.dry_run:
            self.start()
        else:
            print(f"    would sample {self.name} every {self.every:.0f} s", flush=True)
        return self

    def __exit__(self, *_: object) -> None:
        self.halt.set()


def peak(fault: Fault, name: str) -> float | None:
    values = [value for _, value in fault.series.get(name, [])]
    return max(values) if values else None


# ---- shared steps ----

def cordon(ops: Ops, node: str, on: bool) -> None:
    ops.kubectl("cordon" if on else "uncordon", node)


# What a drain leaves in place. kind's stand-ins for RDS, ElastiCache, the mail provider and the partners are single
# pods: evicting one would take it away from every replica at once, which a node's drain on staging never does (they are
# off the nodes, and no pod there has the label). And the
# load generator, which measures the fault and is not part of the system: its Job would end with its pod.
DRAINED = "freightflow.dev/stand-in!=true,freightflow.dev/purpose!=load-generator"


def drain(ops: Ops, node: str) -> None:
    # PodDisruptionBudgets hold: one pod of each workload at a time (maxUnavailable 1).
    ops.kubectl("drain", node, "--ignore-daemonsets", "--delete-emptydir-data", f"--pod-selector={DRAINED}",
                "--timeout=600s", timeout=660)


def pick_node(ops: Ops, selector: str) -> str:
    """A node with a running pod of `selector` (a migrate Job's completed pod has the same name label)."""
    nodes = ops.kubectl("-n", NAMESPACE, "get", "pods", "-l", selector, "--field-selector=status.phase=Running", "-o",
                        "jsonpath={.items[*].spec.nodeName}", dry="node-a node-b").split()
    if not nodes:
        raise RuntimeError(f"no node runs {selector}")
    return sorted(nodes)[0]


def load_result(data: dict, rate: int) -> dict:
    metrics = data.get("metrics", {})
    count = lambda name: int(metrics.get(name, {}).get("values", {}).get("count", 0))  # noqa: E731
    failed = {name.removeprefix("bookings_failed_"): int(values["values"]["count"])
              for name, values in metrics.items()
              if name.startswith("bookings_failed_") and values.get("values", {}).get("count")}
    problems = {name.removeprefix("bookings_problem_").replace("_", "-"): int(values["values"]["count"])
                for name, values in metrics.items()
                if name.startswith("bookings_problem_") and values.get("values", {}).get("count")}
    return {"offered_per_second": rate, "accepted": count("bookings_accepted"), "failed": count("bookings_failed"),
            "failed_by_status": failed, "failed_by_problem": problems}


# Keycloak's access tokens live 5 minutes (the realm's accessTokenLifespan, 300 s) and a Job's are fetched when it
# starts, so a load longer than that is a chain of short Jobs: each SEGMENT long, the next started every STAGGER while
# the body runs. They overlap by SEGMENT - STAGGER, so the load never stops; during an overlap up to twice `rate` is
# offered, which the result records.
SEGMENT, STAGGER = "3m", 150


def with_load(fault: Fault, rate: int, body: Callable[[], dict]) -> dict:
    """Runs `body` while k6 offers `rate` bookings a second from inside the cluster (cloud_knee's Jobs, one after
    another with fresh tokens), then collects the load's result over every Job."""
    ops = fault.ops
    ops.gateway_limits_raised()
    knee = Knee(ops, Path("."), SEGMENT, payers=8, cpu="500m")
    names: list[str] = []
    done = threading.Event()

    def relay() -> None:
        while True:
            names.append(knee.start(rate, SEGMENT, f"{fault.run[-6:]}l{len(names)}"))
            # A dry run shows the first Job only: its pauses take no time, so the chain would never wait.
            if done.wait(None if ops.dry_run else STAGGER):
                return

    try:
        knee.prepare()
        relaying = threading.Thread(target=relay, daemon=True)
        relaying.start()
        # The first Job's setup (accounts, deposits) and a minute of load before the fault.
        ops.pause(90, "the load's setup and a minute of steady load")
        try:
            measured = body()
        finally:
            done.set()
            relaying.join()
        results = [load_result(knee.finish(name, SEGMENT), rate) for name in names]

        def total(key: str) -> dict[str, int]:
            totals: dict[str, int] = {}
            for result in results:
                for name, count in result[key].items():
                    totals[name] = totals.get(name, 0) + count
            return totals

        load = {"offered_per_second": rate, "jobs": len(results),
                "accepted": sum(result["accepted"] for result in results),
                "failed": sum(result["failed"] for result in results),
                "failed_by_status": total("failed_by_status"), "failed_by_problem": total("failed_by_problem"),
                "note": f"Jobs of {SEGMENT}, one started every {STAGGER} s: up to {2 * rate} a second where two "
                        "overlap"}
        return {**measured, "load": load}
    finally:
        knee.cleanup()


# ---- the faults ----

def keda_scale_up(fault: Fault, events: int = 600) -> dict:
    """notification-service's consumer paused (KEDA's paused-replicas 0), `events` queued on its topics, then resumed:
    the replicas KEDA asks for and how long the lag takes to drain."""
    ops = fault.ops
    ops.gateway_limits_raised()
    import events_to_email as harness

    def lag() -> float:
        out = cluster.kafka("/opt/kafka/bin/kafka-consumer-groups.sh --bootstrap-server {bootstrap} --command-config "
                            "{config} --describe --group notification-service 2> /dev/null", user="notification")
        total = 0
        for line in out.splitlines():
            fields = line.split()
            if len(fields) >= 6 and fields[0] == "notification-service" and fields[5].isdigit():
                total += int(fields[5])
        return total

    def replicas() -> float:
        return float(ops.kubectl("-n", NAMESPACE, "get", "deployment", "notification-service", "-o",
                                 "jsonpath={.status.replicas}", dry="2") or 0)

    ops.argo_sync("notification-service", on=False)
    try:
        ops.kubectl("-n", NAMESPACE, "annotate", "scaledobject", "notification-service",
                    "autoscaling.keda.sh/paused-replicas=0", "--overwrite")
        queued = 0.0
        try:
            ops.wait("notification-service has no pods", lambda: ops.deployment_ready("notification-service") == 0,
                     300, every=5)
            batch = 0
            while not ops.dry_run and lag() < events:
                # 20 bookings at 4 a second; each makes several events on notification's two topics.
                harness.steady(fault.account, f"keda-{fault.run}", 4.0, 5, 50_000 + batch * 20)
                batch += 1
            if ops.dry_run:
                print(f"    would book at 4 a second until notification's lag reaches {events} events", flush=True)
            queued = lag() if not ops.dry_run else events
            log(f"keda: {queued:.0f} events waiting; resuming the consumer")
        finally:
            ops.kubectl("-n", NAMESPACE, "annotate", "scaledobject", "notification-service",
                        "autoscaling.keda.sh/paused-replicas-")
        with Sampler(fault, "notification_replicas", replicas), Sampler(fault, "notification_lag", lag, every=10):
            drained = ops.wait("notification's lag is drained", lambda: lag() == 0, 1800, every=10)
            ops.pause(60, "the replicas after the lag drained")
    finally:
        ops.argo_sync("notification-service", on=True)
    return {"note": f"notification-service's consumer paused until {queued:.0f} events waited, then resumed",
            "events_queued": queued, "lag_drained_seconds": round(drained),
            "replicas_peak": peak(fault, "notification_replicas")}


def rollout_under_load(fault: Fault, rate: int = 4) -> dict:
    """logistics, banking and notification rolled in turn while k6 offers `rate` bookings a second inside the cluster."""
    ops = fault.ops

    def roll() -> dict:
        times = {}
        for service in SERVICES:
            log(f"rolling {service} under load")
            started = time.monotonic()
            ops.kubectl("-n", NAMESPACE, "rollout", "restart", f"deployment/{service}")
            ops.rollout(service)
            times[service] = round(time.monotonic() - started)
        return {"rolled_seconds": times}

    measured = with_load(fault, rate, roll)
    return {"note": f"{', '.join(SERVICES)} rolled in turn at {rate} bookings a second from inside the cluster",
            **measured}


def keycloak_pod_lost(fault: Fault) -> dict:
    """One of the two Keycloak instances killed: tokens keep being issued by the other, and no booking is refused."""
    ops = fault.ops
    import keycloak_token
    pods = ops.ready_pods("app=keycloak")
    if len(pods) < 2:
        raise RuntimeError(f"keycloak has {len(pods)} ready instance(s); the experiment needs two")
    victim = sorted(pods)[0]
    issued = {"ok": 0, "failed": 0}

    def mint() -> float:
        try:
            keycloak_token.token_for("customer-hanseatic-imports")
            issued["ok"] += 1
        except (Exception, SystemExit):  # noqa: BLE001 counted
            issued["failed"] += 1
        return float(issued["failed"])

    with Sampler(fault, "token_failures", mint, every=2):
        ops.kubectl("-n", NAMESPACE, "delete", "pod", victim, "--grace-period=0", "--force")
        back = ops.wait("two Keycloak instances are ready again",
                        lambda: len(ops.ready_pods("app=keycloak")) >= 2, 900, every=5)
    return {"note": f"Keycloak pod {victim} killed (grace period 0); the other kept serving",
            "replaced_seconds": round(back), "tokens_issued": issued["ok"], "tokens_refused": issued["failed"]}


def valkey_primary_lost(fault: Fault) -> dict:
    """ElastiCache's test failover of the Valkey primary: the gateway's rate limiter fails closed (503) until the
    replica is promoted."""
    ops = fault.ops

    def primary() -> tuple[str, str]:
        group = ops.aws("elasticache", "describe-replication-groups", "--replication-group-id", VALKEY_GROUP,
                        dry={"ReplicationGroups": [{"Status": "available", "NodeGroups": [{"NodeGroupId": "0001",
                             "NodeGroupMembers": [{"CacheClusterId": f"{VALKEY_GROUP}-001", "CurrentRole": "primary",
                                                   "PreferredAvailabilityZone": f"{REGION}a"}]}]}]})
        node_group = group["ReplicationGroups"][0]["NodeGroups"][0]
        member = next(m for m in node_group["NodeGroupMembers"] if m.get("CurrentRole") == "primary")
        return member["CacheClusterId"], group["ReplicationGroups"][0]["Status"]

    before, _ = primary()
    started = time.monotonic()
    ops.aws("elasticache", "test-failover", "--replication-group-id", VALKEY_GROUP, "--node-group-id", "0001",
            dry={"ReplicationGroup": {"Status": "modifying"}})
    promoted = ops.wait("another node is Valkey's primary and the group is available",
                        lambda: (lambda p: p[0] != before and p[1] == "available")(primary()), 1800, every=10)
    after, _ = primary()
    return {"note": f"ElastiCache test failover of {VALKEY_GROUP}: primary {before} replaced by {after}",
            "promoted_seconds": round(promoted or (time.monotonic() - started))}


def under_replicated(described: str) -> list[str]:
    """The topics of `kafka-topics.sh --describe` without three replicas and two in sync to write (ADR 0054)."""
    topics = [line for line in described.splitlines() if line.startswith("Topic: freightflow.")
              and "ReplicationFactor:" in line]
    if not topics:
        raise RuntimeError("no freightflow topic described")
    return [line.split()[1] for line in topics
            if line.split("ReplicationFactor:", 1)[1].split()[0] != "3" or "min.insync.replicas=2" not in line]


def kafka_broker_lost(fault: Fault, hold: int = 120) -> dict:
    """A broker's pod killed, then its node drained and held cordoned: every topic stays writable (minimum in-sync
    replicas 2 of 3), events wait at most seconds in the outboxes, and the auditor finds them in order."""
    ops = fault.ops
    if not ops.dry_run:
        wrong = under_replicated(cluster.kafka("/opt/kafka/bin/kafka-topics.sh --bootstrap-server {bootstrap} "
                                               "--command-config {config} --describe", user="monitoring"))
        if wrong:
            raise RuntimeError(f"not three replicas with two in sync: {', '.join(wrong)}")
    brokers = ops.ready_pods(f"strimzi.io/cluster={cluster.KAFKA_CLUSTER},strimzi.io/broker-role=true")
    victim = sorted(brokers)[-1]
    age = lambda: float(cluster.count("logistics", OUTBOX_AGE))  # noqa: E731
    with Sampler(fault, "logistics_outbox_oldest_seconds", age):
        ops.kubectl("-n", NAMESPACE, "delete", "pod", victim, "--grace-period=0", "--force")
        back = ops.wait(f"{victim} is ready again", lambda: victim in ops.ready_pods(
            f"strimzi.io/cluster={cluster.KAFKA_CLUSTER},strimzi.io/broker-role=true"), 900, every=5)
        node = ops.node_of(victim)
        cordon(ops, node, True)
        try:
            drain(ops, node)
            ops.pause(hold, f"{node} drained, its broker away")
        finally:
            cordon(ops, node, False)
        rejoined = ops.wait(f"{victim} is ready after the drain", lambda: victim in ops.ready_pods(
            f"strimzi.io/cluster={cluster.KAFKA_CLUSTER},strimzi.io/broker-role=true"), 1200, every=10)
    return {"note": f"broker {victim} killed, then its node {node} drained and held cordoned {hold} s",
            "pod_replaced_seconds": round(back), "after_drain_ready_seconds": round(rejoined),
            "outbox_oldest_unpublished_peak_seconds": peak(fault, "logistics_outbox_oldest_seconds")}


def node_drained_during_rollout(fault: Fault, rate: int = 4) -> dict:
    """A node holding a logistics pod drained while logistics rolls, under load from inside the cluster."""
    ops = fault.ops
    node = ""

    def both() -> dict:
        nonlocal node
        node = pick_node(ops, "app.kubernetes.io/name=logistics-service")
        ops.kubectl("-n", NAMESPACE, "rollout", "restart", "deployment/logistics-service")
        cordon(ops, node, True)
        try:
            started = time.monotonic()
            drain(ops, node)
            drained = time.monotonic() - started
            ops.rollout("logistics-service")
        finally:
            cordon(ops, node, False)
        return {"drained_seconds": round(drained), "node": node}

    measured = with_load(fault, rate, both)
    return {"note": f"{node} drained while logistics-service rolled, {rate} bookings a second inside the cluster",
            **measured}


def db_instance(ops: Ops, database: str) -> dict:
    """The RDS instance the service uses now: by its address in the service's own environment (a restore moves it)."""
    url = ops.kubectl("-n", NAMESPACE, "get", "deployment", f"{database}-service", "-o",
                      "jsonpath={.spec.template.spec.containers[0].env[?(@.name==\"" + database.upper() +
                      "_DB_URL\")].value}", dry=f"jdbc:postgresql://{NAME}-{database}.x.{REGION}.rds.amazonaws.com:5432/")
    host = url.split("//", 1)[1].split(":", 1)[0].split("/", 1)[0]
    instances = ops.aws("rds", "describe-db-instances", dry={"DBInstances": [{
        "DBInstanceIdentifier": f"{NAME}-{database}", "Endpoint": {"Address": host}, "DBInstanceStatus": "available",
        "AvailabilityZone": f"{REGION}a", "SecondaryAvailabilityZone": f"{REGION}b", "MultiAZ": True}]})
    for instance in instances["DBInstances"]:
        if instance.get("Endpoint", {}).get("Address") == host:
            return instance
    raise RuntimeError(f"no RDS instance at {host}")


def rds_failover_start(ops: Ops, database: str = "", instance: dict | None = None) -> dict:
    """Reboots the instance with failover; what rds_failover_wait needs."""
    instance = instance or db_instance(ops, database)
    identifier, zone = instance["DBInstanceIdentifier"], instance["AvailabilityZone"]
    if not instance.get("MultiAZ"):
        raise RuntimeError(f"{identifier} is not Multi-AZ")
    log(f"rds: {identifier} rebooted with failover from {zone}")
    ops.aws("rds", "reboot-db-instance", "--db-instance-identifier", identifier, "--force-failover",
            dry={"DBInstance": {"DBInstanceStatus": "rebooting"}})
    return {"instance": identifier, "from_zone": zone, "started": time.monotonic()}


def rds_failover_wait(ops: Ops, started: dict) -> dict:
    identifier, zone = started["instance"], started["from_zone"]

    def state() -> dict:
        return ops.aws("rds", "describe-db-instances", "--db-instance-identifier", identifier, dry={"DBInstances": [{
            "DBInstanceStatus": "available", "AvailabilityZone": f"{REGION}b"}]})["DBInstances"][0]
    ops.wait(f"{identifier} is available in another zone",
             lambda: (lambda s: s["DBInstanceStatus"] == "available" and s["AvailabilityZone"] != zone)(state()),
             1800, every=5)
    return {"instance": identifier, "from_zone": zone, "to_zone": state()["AvailabilityZone"],
            "available_again_seconds": round(time.monotonic() - started["started"])}


def rds_failover_one(ops: Ops, database: str = "", instance: dict | None = None) -> dict:
    return rds_failover_wait(ops, rds_failover_start(ops, database, instance))


def rds_failover(fault: Fault, databases: tuple[str, ...] = ("banking", "logistics"), between: int = 300) -> dict:
    """Multi-AZ failover under the steady state: banking's instance, then logistics'. Banking's writes are the
    payments (bookings wait for them), logistics' the bookings themselves."""
    ops = fault.ops
    results = []
    waiting = lambda: float(cluster.count("logistics", "SELECT count(*) FROM shipments "  # noqa: E731
                                                       "WHERE status = 'AWAITING_PAYMENT'"))
    with Sampler(fault, "awaiting_payment", waiting):
        for index, database in enumerate(databases):
            if index:
                ops.pause(between, "the system back to its steady state between the two failovers")
            results.append(rds_failover_one(ops, database))
    return {"note": "RDS Multi-AZ failover, " + ", then ".join(f"{r['instance']} {r['from_zone']} to {r['to_zone']}"
                                                              for r in results),
            "failovers": results, "awaiting_payment_peak": peak(fault, "awaiting_payment")}


def zone_lost(fault: Fault, zone: str | None = None, hold: int = 900) -> dict:
    """One availability zone lost: its nodes cordoned, its private subnets' network ACL denying everything, RDS and
    ElastiCache failed over where their primary is there; held, then put back. Kubernetes evicts the lost nodes' pods
    itself (NotReady, then 300 s of tolerance), as it would in a real loss. Not AWS FIS: its actions are billed per
    action-minute, and these are not. The public subnets (the load balancer's nodes) are left alone."""
    ops = fault.ops
    banking = db_instance(ops, "banking")
    zone = zone or banking["AvailabilityZone"]
    vpc = ops.aws("ec2", "describe-vpcs", "--filters", f"Name=tag:Name,Values={NAME}",
                  dry={"Vpcs": [{"VpcId": "vpc-0example"}]})["Vpcs"][0]["VpcId"]
    subnets = [s["SubnetId"] for s in ops.aws(
        "ec2", "describe-subnets", "--filters", f"Name=vpc-id,Values={vpc}", f"Name=availability-zone,Values={zone}",
        f"Name=tag:Name,Values={NAME}-private-{zone}", dry={"Subnets": [{"SubnetId": "subnet-0example"}]})["Subnets"]]
    nodes = ops.kubectl("get", "nodes", "-l", f"topology.kubernetes.io/zone={zone}", "-o",
                        "jsonpath={.items[*].metadata.name}", dry="ip-10-40-1-23.eu-central-1.compute.internal").split()
    log(f"zone {zone}: {len(nodes)} nodes, subnets {', '.join(subnets)}")
    restored: list[tuple[str, str]] = []
    acl = None
    failovers: list[dict] = []
    rebooting: list[dict] = []
    started = time.monotonic()
    try:
        for node in nodes:
            cordon(ops, node, True)
        acl = ops.aws("ec2", "create-network-acl", "--vpc-id", vpc, "--tag-specifications",
                      "ResourceType=network-acl,Tags=[{Key=Name,Value=" + NAME + "-zone-lost},"
                      "{Key=environment,Value=" + NAME.removeprefix("freightflow-") + "},"
                      "{Key=service,Value=freightflow},{Key=purpose,Value=chaos}]",
                      dry={"NetworkAcl": {"NetworkAclId": "acl-0example"}})["NetworkAcl"]["NetworkAclId"]
        # A new network ACL denies everything in and out until rules are added; none are.
        associations = ops.aws("ec2", "describe-network-acls", "--filters",
                               f"Name=association.subnet-id,Values={','.join(subnets)}",
                               dry={"NetworkAcls": [{"NetworkAclId": "acl-0default", "Associations": [
                                   {"SubnetId": "subnet-0example", "NetworkAclAssociationId": "aclassoc-0example"}]}]})
        for network_acl in associations["NetworkAcls"]:
            for association in network_acl["Associations"]:
                if association["SubnetId"] in subnets:
                    new = ops.aws("ec2", "replace-network-acl-association", "--association-id",
                                  association["NetworkAclAssociationId"], "--network-acl-id", acl,
                                  dry={"NewAssociationId": "aclassoc-0new"})["NewAssociationId"]
                    restored.append((new, network_acl["NetworkAclId"]))
        log(f"zone {zone}: cut off at {round(time.monotonic() - started)} s")
        # Every Multi-AZ instance of the environment whose primary is in the lost zone, Keycloak's and a restored
        # one included.
        for instance in ops.aws("rds", "describe-db-instances", dry={"DBInstances": [{
                "DBInstanceIdentifier": f"{NAME}-banking", "MultiAZ": True, "AvailabilityZone": zone}]})["DBInstances"]:
            if (instance["DBInstanceIdentifier"].startswith(f"{NAME}-") and instance.get("MultiAZ")
                    and instance["AvailabilityZone"] == zone):
                rebooting.append(rds_failover_start(ops, instance=instance))
        # Started together, as the zone's loss would start them, then awaited.
        failovers.extend(rds_failover_wait(ops, started) for started in rebooting)
        group = ops.aws("elasticache", "describe-replication-groups", "--replication-group-id", VALKEY_GROUP,
                        dry={"ReplicationGroups": [{"NodeGroups": [{"NodeGroupMembers": [
                            {"CurrentRole": "primary", "PreferredAvailabilityZone": zone}]}]}]})
        valkey_primary_zone = next(m["PreferredAvailabilityZone"] for m in group["ReplicationGroups"][0]
                                   ["NodeGroups"][0]["NodeGroupMembers"] if m.get("CurrentRole") == "primary")
        if valkey_primary_zone == zone:
            failovers.append({"valkey": valkey_primary_lost(fault)})
        ops.pause(max(0, hold - (time.monotonic() - started)), f"zone {zone} lost")
    finally:
        for association, original in restored:
            ops.aws("ec2", "replace-network-acl-association", "--association-id", association, "--network-acl-id",
                    original, dry={"NewAssociationId": "aclassoc-0back"})
        if acl:
            ops.aws("ec2", "delete-network-acl", "--network-acl-id", acl)
        for node in nodes:
            cordon(ops, node, False)
    lost = round(time.monotonic() - started)
    back = ops.wait(f"every node in {zone} is Ready", lambda: all(
        ops.kubectl("get", "node", node, "-o", "jsonpath={.status.conditions[?(@.type==\"Ready\")].status}",
                    dry="True", check=False).strip() in ("True", "") for node in nodes), 1200, every=10)
    return {"note": f"zone {zone} lost for {lost} s: {len(nodes)} nodes cordoned, {len(subnets)} private subnet(s) "
                    f"denied all traffic, {len(failovers)} failover(s)",
            "zone": zone, "nodes": nodes, "failovers": failovers, "nodes_ready_again_seconds": round(back)}


def pitr_restore(fault: Fault, database: str = "banking", minutes_back: int = 10) -> dict:
    """RDS point-in-time restore of `database` to a new Multi-AZ instance, `minutes_back` minutes ago, from RDS's own
    automated backups (AWS Backup takes no continuous backup on demand, and its plan's first one is at 01:00, after
    the session). Then as docs/runbooks/restore.md does it on the laptop: the service stopped, scripts/after_restore.py
    against the restored instance, the service pointed at it through its Argo CD application and started.

    The service stays on the restored instance for the rest of the session (the root's sync is off); the teardown
    deletes it (scripts/staging_teardown.sh)."""
    ops = fault.ops
    service = f"{database}-service"
    source = db_instance(ops, database)
    target = f"{NAME}-{database}-restored"
    details = ops.aws("rds", "describe-db-instances", "--db-instance-identifier", source["DBInstanceIdentifier"],
                      dry={"DBInstances": [{"DBSubnetGroup": {"DBSubnetGroupName": NAME},
                                            "VpcSecurityGroups": [{"VpcSecurityGroupId": "sg-0example"}],
                                            "DBParameterGroups": [{"DBParameterGroupName": f"{NAME}-postgres17"}],
                                            "LatestRestorableTime": "2026-12-09T10:00:00+00:00"}]})["DBInstances"][0]
    latest = datetime.fromisoformat(details["LatestRestorableTime"].replace("Z", "+00:00"))
    point = min(datetime.now(timezone.utc) - timedelta(minutes=minutes_back), latest).replace(microsecond=0)
    environment = NAME.removeprefix("freightflow-")
    requested = time.monotonic()
    ops.aws("rds", "restore-db-instance-to-point-in-time",
            "--source-db-instance-identifier", source["DBInstanceIdentifier"],
            "--target-db-instance-identifier", target, "--restore-time", point.isoformat().replace("+00:00", "Z"),
            "--db-subnet-group-name", details["DBSubnetGroup"]["DBSubnetGroupName"],
            "--vpc-security-group-ids", *[g["VpcSecurityGroupId"] for g in details["VpcSecurityGroups"]],
            "--db-parameter-group-name", details["DBParameterGroups"][0]["DBParameterGroupName"],
            "--multi-az", "--no-publicly-accessible", "--ca-certificate-identifier", "rds-ca-rsa2048-g1",
            "--copy-tags-to-snapshot", "--tags", f"Key=environment,Value={environment}", "Key=service,Value=freightflow",
            "Key=purpose,Value=restore-drill", f"Key=freightflow.dev/database,Value={database}",
            dry={"DBInstance": {"DBInstanceStatus": "creating"}})

    def restored() -> dict:
        return ops.aws("rds", "describe-db-instances", "--db-instance-identifier", target, dry={"DBInstances": [{
            "DBInstanceStatus": "available", "Endpoint": {"Address": f"{target}.x.{REGION}.rds.amazonaws.com"}}]}
        )["DBInstances"][0]
    ops.wait(f"{target} is available", lambda: restored()["DBInstanceStatus"] == "available", 5400, every=30)
    restore_seconds = time.monotonic() - requested
    host = restored()["Endpoint"]["Address"]
    log(f"pitr: {target} available after {restore_seconds:.0f} s, restored to {point.isoformat()}")

    ops.argo_sync(service, on=False)
    stopped = time.monotonic()
    ops.kubectl("-n", NAMESPACE, "scale", f"deployment/{service}", "--replicas=0")
    ops.wait(f"{service} has no pods", lambda: not ops.kubectl(
        "-n", NAMESPACE, "get", "pods", "-l", f"app.kubernetes.io/name={service}", "-o", "name", dry=""), 600, every=5)
    record = Path(tempfile.gettempdir()) / f"after-restore-{fault.run}.json"
    ops.sh([sys.executable, str(Path(__file__).resolve().parent / "after_restore.py"), database, "--host", host,
            "--json", str(record)], timeout=1800)
    # Through the application, so Argo CD keeps owning the service: one Helm parameter over its value files.
    ops.kubectl("-n", "argocd", "patch", "application", service, "--type", "merge", "-p", json.dumps(
        {"spec": {"source": {"helm": {"parameters": [{"name": f"aws.postgres.{database}.host", "value": host}]}}}}))
    ops.argo_sync(service, on=True)
    ops.wait(f"Argo CD has synced {service} onto {target}", lambda: ops.app_healthy(service), 900, every=10)
    ops.kubectl("-n", NAMESPACE, "scale", f"deployment/{service}", "--replicas=2")
    ops.rollout(service)
    serving = time.monotonic() - stopped
    after = json.loads(record.read_text()) if record.exists() else {}
    record.unlink(missing_ok=True)
    return {"note": f"{database} restored to {point.isoformat()} ({minutes_back} min back) as {target}, "
                    f"{service} stopped, repaired by after_restore.py and started on it",
            "restored_to": point.isoformat(), "restore_seconds": round(restore_seconds),
            "service_stopped_seconds": round(serving), "after_restore": after, "instance": target}


# name: (fault, hypothesis, where it runs for real)
EXPERIMENTS: dict[str, tuple[Callable[..., dict], str, set[str]]] = {
    "keda-scale-up": (keda_scale_up, "With 600 events waiting, KEDA scales notification-service up at one replica per "
                                     "50 events, to at most 6, the lag drains, and bookings are unaffected.",
                      {"kind", "staging"}),
    "rollout-under-load": (rollout_under_load, "logistics, banking and notification rolled in turn at 4 bookings a "
                                               "second fail no request.", {"kind", "staging"}),
    "keycloak-pod-lost": (keycloak_pod_lost, "With one of two Keycloak instances killed, tokens are still issued and "
                                             "no booking is refused.", {"kind", "staging"}),
    "valkey-primary-lost": (valkey_primary_lost, "While the Valkey replica is promoted the money routes fail closed "
                                                 "(503) for seconds; nothing goes unbudgeted, and all resumes.",
                            {"staging"}),
    "kafka-broker-lost": (kafka_broker_lost, "With one broker of three gone, every topic stays writable, events wait "
                                             "seconds at most, and every event is on its topic once and in order.",
                          {"kind", "staging"}),
    "node-drained-during-rollout": (node_drained_during_rollout, "A node drained while logistics rolls fails no "
                                                                 "request.", {"kind", "staging"}),
    "rds-failover": (rds_failover, "A Multi-AZ failover stops writes to that database for about a minute or two; "
                                   "bookings and payments wait or are refused with a reason, none is lost, and every "
                                   "one settles.", {"staging"}),
    "pitr-restore": (pitr_restore, "Banking restored 10 minutes back is repaired before it serves (lost holds made "
                                   "again, sequences past the topics), every booking settles, and the auditor passes.",
                     {"staging"}),
    "zone-lost": (zone_lost, "With one zone of three lost, the system keeps booking from the other two after the "
                             "failovers, every topic stays writable, and nothing is lost.", {"staging"}),
}


def call(name: str, fault: Fault) -> dict:
    function, _, where = EXPERIMENTS[name]
    target = fault.ops.target
    if target not in where and not fault.ops.dry_run:
        raise SystemExit(f"{name} needs AWS: on {target} only its dry run (--dry-run)")
    result = function(fault)
    if fault.series:
        result["series"] = fault.series
    return json.loads(json.dumps(result, default=str))
