"""Every database's connections fit what it admits, at the most replicas an environment can run (ADR 0063).

A service's connection pool is per pod. At its autoscaler's ceiling, plus the one pod a rollout adds (maxSurge 1,
deploy/charts/freightflow-lib), plus its migrate Job, the pools must fit the database's max_connections, or new pods
cannot connect while old ones still hold theirs: on kind, two replicas of a 32-connection pool and a rollout's third
filled PostgreSQL's 97 and failed bookings (the rollout test, 2026-12-04).

Reads the manifests an environment renders (deploy/check-environment.sh writes one file per Application) and the
environment's limits (deploy/environments/<env>/connections.yaml, `<database>: <max connections>`). A service with a
database must state its pool (`<DATABASE>_DB_MAX_POOL_SIZE`).

    python scripts/connection_budget.py --manifests <dir> --limits deploy/environments/staging/connections.yaml
    python scripts/connection_budget.py --self-test

Standard library only.
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

POOL = re.compile(r"- name: (?P<db>[A-Z]+)_DB_MAX_POOL_SIZE\s+value: \"?(?P<size>\d+)\"?")
URL = re.compile(r"- name: (?P<db>[A-Z]+)_DB_URL\b")
SURGE = 1          # the Deployment's maxSurge
MIGRATE = 2        # the migrate Job: Flyway's connection and its lock connection


def documents(text: str) -> list[str]:
    return [d for d in re.split(r"^---\s*$", text, flags=re.M) if d.strip()]


def kind(document: str) -> str:
    match = re.search(r"^kind: (\S+)", document, flags=re.M)
    return match.group(1) if match else ""


def name(document: str) -> str:
    match = re.search(r"^metadata:\n(?:  .*\n)*?  name: (\S+)", document, flags=re.M)
    return match.group(1) if match else ""


def ceilings(manifests: str) -> dict[str, int]:
    """The most replicas each Deployment can have: its autoscaler's maximum, or its fixed count."""
    result: dict[str, int] = {}
    for document in documents(manifests):
        if kind(document) == "HorizontalPodAutoscaler":
            target = re.search(r"scaleTargetRef:\n(?:\s+.*\n)*?\s+name: (\S+)", document).group(1)
            result[target] = int(re.search(r"maxReplicas: (\d+)", document).group(1))
        elif kind(document) == "ScaledObject":
            target = re.search(r"scaleTargetRef:\n\s+name: (\S+)", document).group(1)
            result[target] = int(re.search(r"maxReplicaCount: (\d+)", document).group(1))
    for document in documents(manifests):
        if kind(document) == "Deployment" and name(document) not in result:
            replicas = re.search(r"^  replicas: (\d+)", document, flags=re.M)
            result[name(document)] = int(replicas.group(1)) if replicas else 1
    return result


def demand(manifests: str) -> tuple[dict[str, int], list[str]]:
    """Connections each database must admit, and the services that use one without stating their pool."""
    most = ceilings(manifests)
    needed: dict[str, int] = {}
    unstated = []
    for document in documents(manifests):
        if kind(document) != "Deployment":
            continue
        databases = {m["db"] for m in URL.finditer(document)}
        pools = {m["db"]: int(m["size"]) for m in POOL.finditer(document)}
        for database in sorted(databases):
            if database not in pools:
                unstated.append(f"{name(document)} ({database.lower()})")
                continue
            replicas = most.get(name(document), 1)
            needed[database.lower()] = needed.get(database.lower(), 0) + (replicas + SURGE) * pools[database] + MIGRATE
    return needed, unstated


def limits_from(path: Path) -> dict[str, int]:
    limits = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.split("#", 1)[0].strip()
        if line:
            database, value = (part.strip() for part in line.split(":", 1))
            limits[database] = int(value)
    return limits


def judge(needed: dict[str, int], unstated: list[str], limits: dict[str, int]) -> list[str]:
    problems = [f"{service}: no {service.split('(')[1].rstrip(')').upper()}_DB_MAX_POOL_SIZE" for service in unstated]
    for database, connections in sorted(needed.items()):
        limit = limits.get(database)
        if limit is None:
            problems.append(f"{database}: no limit in the environment's connections.yaml")
        elif connections > limit:
            problems.append(f"{database}: needs {connections} connections at its ceiling, admits {limit}")
        else:
            print(f"ok   {database}: {connections} of {limit} connections at its ceiling")
    return problems


def self_test() -> bool:
    deployment = """kind: Deployment
metadata:
  name: banking-service
spec:
{replicas}  template:
    spec:
      containers:
        - env:
            - name: BANKING_DB_URL
              value: "jdbc:postgresql://db/banking"
{pool}"""
    hpa = """kind: HorizontalPodAutoscaler
metadata:
  name: banking-service
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: banking-service
  minReplicas: 2
  maxReplicas: 6
"""
    pool16 = '            - name: BANKING_DB_MAX_POOL_SIZE\n              value: "16"\n'
    pool32 = '            - name: BANKING_DB_MAX_POOL_SIZE\n              value: "32"\n'
    cases = [
        ("fixed two replicas, pool 16, limit 97", deployment.format(replicas="  replicas: 2\n", pool=pool16), 97, 0),
        ("fixed two replicas, pool 32, limit 97", deployment.format(replicas="  replicas: 2\n", pool=pool32), 97, 1),
        ("HPA to six, pool 16, limit 200", deployment.format(replicas="", pool=pool16) + "---\n" + hpa, 200, 0),
        ("HPA to six, pool 32, limit 200", deployment.format(replicas="", pool=pool32) + "---\n" + hpa, 200, 1),
        ("a database without a stated pool", deployment.format(replicas="  replicas: 1\n", pool=""), 200, 1),
    ]
    ok = True
    for label, manifests, limit, expected in cases:
        needed, unstated = demand(manifests)
        got = len(judge(needed, unstated, {"banking": limit}))
        ok &= got == expected
        print(f"{'ok  ' if got == expected else 'FAIL'} {label}: {got} problem(s), expected {expected}")
    return ok


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--manifests", help="a directory of rendered manifests")
    parser.add_argument("--limits", help="the environment's connections.yaml")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        return 0 if self_test() else 1
    manifests = "\n---\n".join(p.read_text(encoding="utf-8") for p in sorted(Path(args.manifests).glob("*.yaml")))
    needed, unstated = demand(manifests)
    problems = judge(needed, unstated, limits_from(Path(args.limits)))
    for problem in problems:
        print(f"FAIL {problem}")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
