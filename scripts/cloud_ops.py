"""What the cloud experiments, the in-cluster knee and the session runner share (ADR 0066, docs/chaos/cloud-sessions.md).

Every command that changes or reads the cluster or AWS goes through `Ops`, so a dry run prints each one in order and
runs none: with `dry_run`, nothing is called, not even a read; a read returns the sample the caller gives (`dry=`), so
the code after it takes the same path it would on staging. A dry run needs no cluster, no credentials and no network.

    ops = Ops(target="staging", dry_run=True)
    zone = ops.aws("elasticache", "describe-replication-groups", ..., dry={...})

Targets: `kind` (deploy/kind/up.sh, FREIGHTFLOW_TARGET=kubernetes, Helm releases, no Argo CD, no AWS) and `staging`
(FREIGHTFLOW_TARGET=remote with FREIGHTFLOW_CLUSTER=1: Argo CD owns every workload, AWS in eu-central-1).

Standard library only.
"""
from __future__ import annotations

import json
import os
import shlex
import subprocess
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable

REPOSITORY = Path(__file__).resolve().parent.parent
NAMESPACE = os.environ.get("FREIGHTFLOW_NAMESPACE", "freightflow")
REGION = os.environ.get("AWS_REGION", "eu-central-1")
BACKUP_REGION = os.environ.get("FREIGHTFLOW_BACKUP_REGION", "eu-west-1")
ENVIRONMENT = os.environ.get("FREIGHTFLOW_ENVIRONMENT", "staging")
NAME = f"freightflow-{ENVIRONMENT}"
# Staging's root application (deploy/argocd/staging/root.yaml).
ROOT_APP = ENVIRONMENT
# The gateway's limits while load is offered from inside the cluster (the knee, a rollout under load): one customer's
# bookings are limited to 2 a second (api-gateway's application.yml), which is the gateway's protection, not what the
# experiments measure. deploy/kind/rollout-test.sh raises them the same way.
GATEWAY_LIMITS = {"RATE_LIMIT_BOOKING_RPS": "500", "RATE_LIMIT_BOOKING_BURST": "1000",
                  "RATE_LIMIT_MONEY_RPS": "500", "RATE_LIMIT_MONEY_BURST": "1000"}
SYNC_ON = {"spec": {"syncPolicy": {"automated": {"prune": True, "selfHeal": True}}}}
SYNC_OFF = {"spec": {"syncPolicy": {"automated": None}}}


def log(message: str) -> None:
    print(f"{datetime.now(timezone.utc):%H:%M:%S} {message}", flush=True)


class Ops:
    def __init__(self, target: str, dry_run: bool = False) -> None:
        if target not in ("kind", "staging"):
            raise ValueError(f"target {target!r}: kind or staging")
        self.target = target
        self.dry_run = dry_run
        self.commands: list[str] = []
        self.limits_raised = False

    # ---- running ----

    def sh(self, argv: list[str], stdin: str | None = None, dry: str = "", check: bool = True,
           timeout: int = 900) -> str:
        line = shlex.join(argv)
        self.commands.append(line)
        if self.dry_run:
            print(f"    would run: {line}" + (" (with input on stdin)" if stdin else ""), flush=True)
            return dry
        result = subprocess.run(argv, input=stdin, capture_output=True, text=True, timeout=timeout)
        if check and result.returncode != 0:
            raise RuntimeError(f"{line[:200]}: {(result.stderr + result.stdout).strip()[-600:]}")
        return result.stdout

    def kubectl(self, *args: str, stdin: str | None = None, dry: str = "", check: bool = True,
                timeout: int = 900) -> str:
        return self.sh(["kubectl", *args], stdin=stdin, dry=dry, check=check, timeout=timeout)

    def apply(self, manifest: dict) -> None:
        if self.dry_run:
            print(f"    would apply {manifest['kind']} {manifest['metadata']['name']}", flush=True)
            self.commands.append(f"kubectl apply {manifest['kind']}/{manifest['metadata']['name']}")
            return
        self.kubectl("apply", "-f", "-", stdin=json.dumps(manifest))

    def aws(self, *args: str, region: str = REGION, dry: Any = None, timeout: int = 900) -> Any:
        """An AWS CLI call; its JSON answer (None when it prints nothing). Staging only: kind has no AWS."""
        if self.target != "staging" and not self.dry_run:
            raise RuntimeError(f"aws {args[0]} {args[1]}: AWS exists only on staging")
        out = self.sh(["aws", *args, "--region", region, "--output", "json"],
                      dry=json.dumps(dry) if dry is not None else "", timeout=timeout)
        return json.loads(out) if out.strip() else None

    def wait(self, what: str, done: Callable[[], bool], timeout: int, every: int = 10) -> float:
        """Seconds until `done()` held; raises after `timeout`."""
        if self.dry_run:
            print(f"    would wait (up to {timeout} s) until {what}", flush=True)
            return 0.0
        started = time.monotonic()
        while not done():
            if time.monotonic() - started > timeout:
                raise TimeoutError(f"not {what} after {timeout} s")
            time.sleep(every)
        return time.monotonic() - started

    def pause(self, seconds: float, why: str) -> None:
        if self.dry_run:
            print(f"    would hold {seconds:.0f} s: {why}", flush=True)
            return
        time.sleep(seconds)

    # ---- Argo CD (staging) ----

    def argo_sync(self, app: str, on: bool) -> None:
        """An application's automated sync on or off. Off, a change made by an experiment is not put back by Argo
        CD's self-heal; on again, Argo CD returns the application to git."""
        if self.target != "staging":
            return
        self.kubectl("-n", "argocd", "patch", "application", app, "--type", "merge", "-p",
                     json.dumps(SYNC_ON if on else SYNC_OFF))

    def root_paused(self) -> None:
        """The root's automation off for the rest of the session: it would put back every application's spec, an
        experiment's pause included. Each application's own sync stays on except while an experiment holds it."""
        self.argo_sync(ROOT_APP, on=False)

    def app_healthy(self, app: str) -> bool:
        state = self.kubectl("-n", "argocd", "get", "application", app, "-o",
                             "jsonpath={.status.sync.status} {.status.health.status}", dry="Synced Healthy")
        return state.split() == ["Synced", "Healthy"]

    def rollout(self, deployment: str, timeout: int = 900) -> None:
        self.kubectl("-n", NAMESPACE, "rollout", "status", f"deployment/{deployment}", f"--timeout={timeout}s",
                     timeout=timeout + 30)

    # ---- the gateway's limits ----

    def gateway_limits_raised(self) -> None:
        """Idempotent: the gateway's booking and money limits raised (GATEWAY_LIMITS), so load offered from inside the
        cluster measures the system and not one customer's limit. On staging the gateway's application is paused
        first (with the root), so Argo CD does not put the limits back; the teardown ends the session anyway."""
        if self.limits_raised:
            return
        self.limits_raised = True
        current = self.kubectl("-n", NAMESPACE, "get", "deployment", "api-gateway", "-o",
                               "jsonpath={range .spec.template.spec.containers[0].env[*]}{.name}={.value}{\"\\n\"}{end}",
                               dry="")
        if all(f"{key}={value}" in current.splitlines() for key, value in GATEWAY_LIMITS.items()):
            log("gateway limits already raised")
            return
        log("gateway limits raised for load from inside the cluster")
        if self.target == "kind":
            self.sh(["helm", "upgrade", "api-gateway", str(REPOSITORY / "deploy" / "charts" / "api-gateway"),
                     "-n", NAMESPACE, "--reuse-values",
                     *[arg for key, value in GATEWAY_LIMITS.items() for arg in ("--set", f"env.{key}={value}")],
                     "--wait", "--timeout", "10m"], timeout=900)
            return
        self.root_paused()
        self.argo_sync("api-gateway", on=False)
        self.kubectl("-n", NAMESPACE, "set", "env", "deployment/api-gateway",
                     *[f"{key}={value}" for key, value in GATEWAY_LIMITS.items()])
        self.rollout("api-gateway")

    # ---- small reads ----

    def deployment_ready(self, name: str) -> int:
        out = self.kubectl("-n", NAMESPACE, "get", "deployment", name, "-o", "jsonpath={.status.readyReplicas}",
                           dry="2")
        return int(out or 0)

    def ready_pods(self, selector: str) -> list[str]:
        out = self.kubectl("-n", NAMESPACE, "get", "pods", "-l", selector, "-o",
                           "jsonpath={range .items[*]}{.metadata.name} {.status.conditions[?(@.type==\"Ready\")].status}"
                           "{\"\\n\"}{end}", dry="pod-0 True\npod-1 True")
        return [line.split()[0] for line in out.splitlines() if line.endswith(" True")]

    def node_of(self, pod: str) -> str:
        return self.kubectl("-n", NAMESPACE, "get", "pod", pod, "-o", "jsonpath={.spec.nodeName}",
                            dry="ip-10-40-1-23.eu-central-1.compute.internal").strip()

    def zone_of(self, node: str) -> str:
        return self.kubectl("get", "node", node, "-o",
                            "jsonpath={.metadata.labels.topology\\.kubernetes\\.io/zone}", dry="eu-central-1a").strip()
