"""Where the stack runs, and how a script reaches its databases and its brokers there (Phase 8, ADR 0066).

FREIGHTFLOW_TARGET says where the system is:
- compose (the default): the laptop's stack; databases and the broker through `docker compose exec`.
- kubernetes: kind (deploy/kind/up.sh); each database is a StatefulSet `<db>-db`, Kafka is Strimzi's.
- remote: staging, reached through its public edge. With FREIGHTFLOW_CLUSTER=1 the script also has kubectl on the
  cluster (the session runner, scripts/cloud_session.py): databases are RDS, reached as their owner from a console pod
  in the cluster (the database bootstrap's image, network policy and secrets), Kafka is Strimzi's. Without it there is
  no way in beyond the edge, and a caller skips what needs one.

    from cluster import TARGET, sql, kafka, has_cluster
    sql("logistics", "SELECT count(*) FROM shipments")
    kafka("/opt/kafka/bin/kafka-topics.sh --bootstrap-server {bootstrap} --command-config {config} --list")

A Kafka command names `{bootstrap}`, `{config}` and `{group}` (a consumer group the principal may use: on compose the
broker's admin may use any, on Kubernetes the auditor reads as `audit-*`, ADR 0054). On Kubernetes it runs in a broker
pod as a KafkaUser of the cluster (the auditor by default, scripts/kafka_users.py), whose password and the CA's root
go in on stdin, never in a process list.

Standard library only.
"""
from __future__ import annotations

import base64
import json
import os
import re
import subprocess
import sys
import threading
import time
import uuid
from functools import lru_cache
from pathlib import Path

REPOSITORY = Path(__file__).resolve().parent.parent
TARGET = os.environ.get("FREIGHTFLOW_TARGET", "compose")
NAMESPACE = os.environ.get("FREIGHTFLOW_NAMESPACE", "freightflow")
ENVIRONMENT = os.environ.get("FREIGHTFLOW_ENVIRONMENT", "staging")
COMPOSE = ["docker", "compose", "--project-directory", str(REPOSITORY)]
KAFKA_CLUSTER = "freightflow"
# The broker image's tools JVM inside the broker's memory limit (ADR 0029), as audit_invariants.py runs it.
TOOL_ENV = 'KAFKA_HEAP_OPTS=-Xmx96m KAFKA_JVM_PERFORMANCE_OPTS="-XX:+UseSerialGC"'
# The console pod for RDS (remote with a cluster): the bootstrap Job's image, labels (its network policy opens RDS's
# port) and secrets; deploy/charts/freightflow-db-bootstrap.
CONSOLE_IMAGE_VALUES = REPOSITORY / "deploy" / "charts" / "freightflow-db-bootstrap" / "values.yaml"


def has_cluster() -> bool:
    """kubectl reaches the cluster the system runs on."""
    return TARGET == "kubernetes" or (TARGET == "remote" and os.environ.get("FREIGHTFLOW_CLUSTER") == "1")


def run(argv: list[str], stdin: str | None = None, timeout: int = 600, check: bool = True) -> str:
    result = subprocess.run(argv, input=stdin, capture_output=True, text=True, timeout=timeout)
    if check and result.returncode != 0:
        # The error first: a reader's output can be megabytes of records, whose tail says nothing.
        raise RuntimeError(f"{' '.join(argv[:4])}: exit {result.returncode}: "
                           f"{(result.stderr.strip() or result.stdout.strip())[-600:]}")
    return result.stdout


def kubectl(*args: str, stdin: str | None = None, timeout: int = 600, check: bool = True) -> str:
    return run(["kubectl", *args], stdin=stdin, timeout=timeout, check=check)


# ---- databases ----

def postgres_host(database: str) -> str:
    """The database's RDS address: where the service connects now (a restore drill moves it), else the environment's
    aws.yaml (scripts/aws_values.py writes it each session)."""
    if has_cluster():
        url = kubectl("-n", NAMESPACE, "get", "deployment", f"{database}-service", "--ignore-not-found", "-o",
                      f"jsonpath={{.spec.template.spec.containers[0].env[?(@.name==\"{database.upper()}_DB_URL\")]"
                      f".value}}", check=False)
        if "//" in url:
            return url.split("//", 1)[1].split(":", 1)[0].split("/", 1)[0]
    text =(REPOSITORY / "deploy" / "environments" / ENVIRONMENT / "aws.yaml").read_text(encoding="utf-8")
    match = re.search(rf"^\s+{database}:\s*\{{\s*host:\s*([^,\s]+)", text, re.MULTILINE)
    if not match:
        raise RuntimeError(f"no aws.postgres.{database}.host in deploy/environments/{ENVIRONMENT}/aws.yaml")
    return match.group(1)


@lru_cache(maxsize=1)
def console_image() -> str:
    match = re.search(r"^image:\s*(\S+)", CONSOLE_IMAGE_VALUES.read_text(encoding="utf-8"), re.MULTILINE)
    if not match:
        raise RuntimeError(f"no image in {CONSOLE_IMAGE_VALUES}")
    return match.group(1)


def console_pod(database: str, host: str) -> str:
    """A pod that holds psql, the database's owner password and RDS's roots, and sleeps: each statement is an exec
    into it, so sampling every few seconds costs no pod start. Recreated when it points at another host (a restore)."""
    name = f"db-console-{database}"
    current = kubectl("-n", NAMESPACE, "get", "pod", name, "--ignore-not-found",
                      "-o", "jsonpath={.metadata.annotations.freightflow\\.dev/host} {.status.phase}").split()
    if current == [host, "Running"]:
        return name
    if current:
        kubectl("-n", NAMESPACE, "delete", "pod", name, "--wait=true", "--timeout=120s")
    pod = {
        "apiVersion": "v1", "kind": "Pod",
        "metadata": {"name": name, "annotations": {"freightflow.dev/host": host},
                     "labels": {"app.kubernetes.io/name": "db-bootstrap", "app.kubernetes.io/part-of": "freightflow",
                                "freightflow.dev/purpose": "session-console"}},
        "spec": {
            "restartPolicy": "Never", "serviceAccountName": "db-bootstrap", "automountServiceAccountToken": False,
            "enableServiceLinks": False, "activeDeadlineSeconds": 43200,
            "securityContext": {"runAsNonRoot": True, "runAsUser": 70, "runAsGroup": 70, "fsGroup": 70,
                                "seccompProfile": {"type": "RuntimeDefault"}},
            "containers": [{
                "name": "psql", "image": console_image(), "command": ["sleep", "43200"],
                "securityContext": {"allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True,
                                    "capabilities": {"drop": ["ALL"]}},
                "env": [{"name": "PGHOST", "value": host}, {"name": "PGDATABASE", "value": database},
                        {"name": "PGUSER", "value": database}, {"name": "PGSSLMODE", "value": "verify-full"},
                        {"name": "PGSSLROOTCERT", "value": "/etc/freightflow/rds-ca/ca.pem"},
                        {"name": "PGCONNECT_TIMEOUT", "value": "10"}],
                "resources": {"requests": {"cpu": "50m", "memory": "32Mi"}, "limits": {"memory": "64Mi"}},
                "volumeMounts": [{"name": "rds-ca", "mountPath": "/etc/freightflow/rds-ca", "readOnly": True},
                                 {"name": "owner", "mountPath": "/run/secrets", "readOnly": True},
                                 {"name": "tmp", "mountPath": "/tmp"}],
            }],
            "volumes": [
                {"name": "rds-ca", "configMap": {"name": "rds-ca", "items": [{"key": "ca.pem", "path": "ca.pem"}]}},
                {"name": "owner", "secret": {"secretName": f"{database}-db-owner", "defaultMode": 0o440,
                                             "items": [{"key": "password", "path": "owner_password"}]}},
                {"name": "tmp", "emptyDir": {"medium": "Memory", "sizeLimit": "1Mi"}},
            ],
        },
    }
    kubectl("-n", NAMESPACE, "apply", "-f", "-", stdin=json.dumps(pod))
    kubectl("-n", NAMESPACE, "wait", f"pod/{name}", "--for=condition=Ready", "--timeout=180s")
    return name


def sql(database: str, statement: str, host: str | None = None, timeout: int = 300) -> str:
    """One statement (or several), as the database's owner on RDS, or its superuser over the socket on compose and kind;
    the output unaligned, tuples only."""
    if TARGET == "compose":
        argv = [*COMPOSE, "exec", "-T", f"{database}-db", "sh", "-c",
                f'psql -U "$POSTGRES_USER" -d {database} -v ON_ERROR_STOP=1 -qtAX']
    elif TARGET == "kubernetes":
        argv = ["kubectl", "-n", NAMESPACE, "exec", "-i", f"statefulset/{database}-db", "-c", "postgres", "--",
                "psql", "-U", "postgres", "-d", database, "-v", "ON_ERROR_STOP=1", "-qtAX"]
    elif has_cluster():
        pod = console_pod(database, host or postgres_host(database))
        argv = ["kubectl", "-n", NAMESPACE, "exec", "-i", pod, "--", "sh", "-c",
                'PGPASSWORD="$(cat /run/secrets/owner_password)" exec psql -v ON_ERROR_STOP=1 -qtAX']
    else:
        raise RuntimeError("no database access through the public edge: set FREIGHTFLOW_CLUSTER=1 with kubectl on "
                           "the cluster")
    return run(argv, stdin=statement, timeout=timeout).strip()


def count(database: str, statement: str) -> int:
    return int(sql(database, statement) or 0)


# ---- Kafka ----

def broker_pod() -> str:
    """A broker to run Kafka's tools in, looked up each time: a drain moves them. A Ready one; a Running one only if
    none is (a broker rejoining after a drain is Running before it serves)."""
    out = kubectl("-n", NAMESPACE, "get", "pods", "-l",
                  f"strimzi.io/cluster={KAFKA_CLUSTER},strimzi.io/broker-role=true",
                  "--field-selector=status.phase=Running", "-o",
                  'jsonpath={range .items[*]}{.metadata.name} {.status.conditions[?(@.type=="Ready")].status}'
                  '{"\\n"}{end}')
    rows = [line.split() for line in out.splitlines() if line.strip()]
    names = [row[0] for row in rows if row[-1] == "True"] or [row[0] for row in rows]
    if not names:
        raise RuntimeError(f"no running broker of the {KAFKA_CLUSTER} Kafka cluster in {NAMESPACE}")
    return sorted(names)[0]


def _secret(namespace: str, name: str, key: str) -> str:
    escaped = key.replace(".", "\\.")
    return base64.b64decode(kubectl("-n", namespace, "get", "secret", name, "-o",
                                    f"jsonpath={{.data.{escaped}}}")).decode()


# One Kafka tool at a time from this process: each is a JVM in a broker's container, inside the broker's memory limit,
# and two at once (a sampler's thread and a wait) were killed there (exit 137) on kind.
KAFKA_TOOL = threading.Lock()


def kafka(command: str, user: str = "auditor", timeout: int = 1800) -> str:
    """A Kafka tool's command line with {bootstrap}, {config} and {group} filled in for the target."""
    if TARGET == "compose":
        filled = command.format(bootstrap="kafka:29092", config="/tmp/kafka-tls/admin.properties",
                                group=f"audit-{uuid.uuid4().hex[:8]}")
        with KAFKA_TOOL:
            return run([*COMPOSE, "exec", "-T", "kafka", "bash", "-c", f"{TOOL_ENV} {filled}"], timeout=timeout)
    if not has_cluster():
        raise RuntimeError("no broker access through the public edge: set FREIGHTFLOW_CLUSTER=1 with kubectl on the "
                           "cluster")
    config = f"/tmp/{user}-{uuid.uuid4().hex[:8]}.properties"
    filled = command.format(bootstrap=f"{KAFKA_CLUSTER}-kafka-bootstrap:9093", config=config,
                            group=f"audit-{uuid.uuid4().hex[:8]}")
    # The password's first line, then the CA's root: written inside the pod, removed when the command ends.
    secrets = _secret(NAMESPACE, user, "password") + "\n" + _secret("cert-manager", "freightflow-internal-ca", "ca.crt")
    script = (f'umask 077; read -r password; cat > {config}.ca; '
              f'printf "security.protocol=SASL_SSL\\nssl.truststore.type=PEM\\nssl.truststore.location={config}.ca\\n'
              f'sasl.mechanism=SCRAM-SHA-512\\nsasl.jaas.config=org.apache.kafka.common.security.scram.ScramLoginModule '
              f'required username=\\"{user}\\" password=\\"%s\\";\\n" "$password" > {config}; '
              f'trap "rm -f {config} {config}.ca" EXIT; {TOOL_ENV} {filled}')
    # Reads only, under a new group each time, so a retry is safe: a broker restarting after a drain or a dropped exec
    # stream is the experiments' own doing, and the next attempt asks a broker that is running then.
    for attempt in range(3):
        try:
            with KAFKA_TOOL:
                return run(["kubectl", "-n", NAMESPACE, "exec", "-i", broker_pod(), "-c", "kafka", "--", "bash",
                            "-c", script], stdin=secrets, timeout=timeout)
        except RuntimeError as error:
            if attempt == 2:
                raise
            print(f"  kafka: {str(error)[:300]}; again in 10 s", file=sys.stderr, flush=True)
            time.sleep(10)
    raise AssertionError("unreachable")
