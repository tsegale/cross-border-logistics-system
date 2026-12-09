"""The knee inside the cluster (docs/chaos/cloud-sessions.md, session 1 step 9): the laptop's k6 script
(benchmarks/k6/booking_knee.js) as a Kubernetes Job against the gateway's Service, one Job per offered rate, raised as
the Resilience workflow raises it on the laptop, until two rates in a row do not keep up.

From inside, because staging's edge is behind WAF, whose rate rule blocks an address past 6,000 requests in 5 minutes
(20 a second): from one runner the load generator would be blocked long before the system's knee. Inside, the Job
calls https://api-gateway.<namespace>.svc:8080 and verifies the gateway's certificate against the internal CA, as the
services do; the edge (WAF and the load balancer) is not part of what this measures.

Each rate:
1. fresh tokens for the operator, the second operator and the customer (they live 5 minutes), in a Secret;
2. the Job: k6 at that rate for --duration, its summary printed between markers and read back from the log;
3. the backlog drained (benchmarks/drain.py, through scripts/cluster.py), which says whether payment kept pace;
4. benchmarks/knee_report.py over everything so far, as on the laptop.

    FREIGHTFLOW_TARGET=remote FREIGHTFLOW_CLUSTER=1 python scripts/cloud_knee.py --target staging --out knee
    FREIGHTFLOW_TARGET=kubernetes python scripts/cloud_knee.py --target kind --rates 4 --duration 30s --cpu 250m
    python scripts/cloud_knee.py --target staging --dry-run

The gateway's limits are raised first (cloud_ops.GATEWAY_LIMITS). The Job, its Secret, ConfigMaps and the two network
policies that let it reach the gateway are labelled freightflow.dev/purpose=load-generator and removed at the end.
"""
from __future__ import annotations

import argparse
import base64
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from cloud_ops import NAMESPACE, REPOSITORY, Ops, log  # noqa: E402

K6_IMAGE = "grafana/k6:2.3.0@sha256:2dd4756ec6e14e62778916e1eb850108e4b499304c02df56760fa0bdb0fba0b8"
SCRIPT = REPOSITORY / "benchmarks" / "k6" / "booking_knee.js"
RATES = [8, 16, 32, 64, 96, 128, 192, 256, 384, 512]
PURPOSE = {"freightflow.dev/purpose": "load-generator"}
LABELS = {"app.kubernetes.io/name": "load-generator", "app.kubernetes.io/part-of": "freightflow", **PURPOSE}
BEGIN, END = "--- k6 summary begin ---", "--- k6 summary end ---"
PERSONAS = {"OPERATOR_TOKEN": "operator", "CHECKER_TOKEN": "second-operator", "CUSTOMER_TOKEN": "customer-namib-exports"}


def seconds(duration: str) -> int:
    match = re.fullmatch(r"(\d+)(s|m)", duration)
    if not match:
        raise SystemExit(f"--duration {duration}: e.g. 30s or 2m")
    return int(match.group(1)) * (60 if match.group(2) == "m" else 1)


def network_policies() -> list[dict]:
    """The load generator may reach the gateway's 8080 and DNS; the gateway accepts it. Policies add up, so these
    open only that flow beside the charts' own."""
    dns = {"to": [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "kube-system"}},
                   "podSelector": {"matchLabels": {"k8s-app": "kube-dns"}}}],
           "ports": [{"port": 53, "protocol": "UDP"}, {"port": 53, "protocol": "TCP"}]}
    gateway = {"matchLabels": {"app.kubernetes.io/name": "api-gateway"}}
    generator = {"matchLabels": {"app.kubernetes.io/name": "load-generator"}}
    return [
        {"apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy",
         "metadata": {"name": "load-generator", "labels": PURPOSE},
         "spec": {"podSelector": generator, "policyTypes": ["Ingress", "Egress"],
                  "egress": [dns, {"to": [{"podSelector": gateway}], "ports": [{"port": 8080, "protocol": "TCP"}]}]}},
        {"apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy",
         "metadata": {"name": "api-gateway-from-load-generator", "labels": PURPOSE},
         "spec": {"podSelector": gateway, "policyTypes": ["Ingress"],
                  "ingress": [{"from": [{"podSelector": generator}], "ports": [{"port": 8080, "protocol": "TCP"}]}]}},
    ]


def job(name: str, rate: int, duration: str, payers: int, cpu: str, tag: str) -> dict:
    env = [{"name": "BASE_URL", "value": f"https://api-gateway.{NAMESPACE}.svc:8080"},
           {"name": "RATE", "value": str(rate)}, {"name": "DURATION", "value": duration},
           {"name": "PAYERS", "value": str(payers)}, {"name": "RUN_TAG", "value": tag},
           {"name": "SUMMARY_FILE", "value": "-"}, {"name": "SSL_CERT_FILE", "value": "/etc/knee/ca/ca.pem"},
           *[{"name": key, "valueFrom": {"secretKeyRef": {"name": name, "key": key}}} for key in PERSONAS]]
    return {
        "apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": name, "labels": LABELS},
        "spec": {
            "backoffLimit": 0, "activeDeadlineSeconds": seconds(duration) + 900, "ttlSecondsAfterFinished": 3600,
            "template": {
                "metadata": {"labels": LABELS},
                "spec": {
                    "restartPolicy": "Never", "automountServiceAccountToken": False, "enableServiceLinks": False,
                    "securityContext": {"runAsNonRoot": True, "runAsUser": 12345, "runAsGroup": 12345,
                                        "seccompProfile": {"type": "RuntimeDefault"}},
                    "containers": [{
                        "name": "k6", "image": K6_IMAGE, "args": ["run", "-q", "/etc/knee/script/booking_knee.js"],
                        "env": env,
                        "securityContext": {"allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True,
                                            "capabilities": {"drop": ["ALL"]}},
                        "resources": {"requests": {"cpu": cpu, "memory": "512Mi"}, "limits": {"memory": "2Gi"}},
                        "volumeMounts": [{"name": "script", "mountPath": "/etc/knee/script", "readOnly": True},
                                         {"name": "ca", "mountPath": "/etc/knee/ca", "readOnly": True},
                                         {"name": "tmp", "mountPath": "/tmp"}],
                    }],
                    "volumes": [{"name": "script", "configMap": {"name": "knee-script"}},
                                {"name": "ca", "configMap": {"name": "knee-ca"}},
                                {"name": "tmp", "emptyDir": {"sizeLimit": "64Mi"}}],
                },
            },
        },
    }


def tokens(ops: Ops) -> dict[str, str]:
    if ops.dry_run:
        return {key: "<token>" for key in PERSONAS}
    import keycloak_token  # the edge's (staging) or the port-forward's (kind) Keycloak; secrets/keycloak.env
    return {key: keycloak_token.token_for(persona) for key, persona in PERSONAS.items()}


def summary(log_text: str) -> dict:
    inside = log_text.split(BEGIN, 1)[1].split(END, 1)[0] if BEGIN in log_text else ""
    if not inside.strip():
        raise RuntimeError(f"no k6 summary in the Job's log; its tail: {log_text[-800:]}")
    return json.loads(inside)


class Knee:
    def __init__(self, ops: Ops, out: Path, duration: str, payers: int, cpu: str) -> None:
        self.ops, self.out, self.duration, self.payers, self.cpu = ops, out, duration, payers, cpu

    def prepare(self) -> None:
        ops = self.ops
        ops.gateway_limits_raised()
        ca = ops.kubectl("-n", "cert-manager", "get", "secret", "freightflow-internal-ca", "-o",
                         "jsonpath={.data.ca\\.crt}", dry=base64.b64encode(b"<the internal CA's root>").decode())
        for manifest in [
            {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "knee-script", "labels": PURPOSE},
             "data": {"booking_knee.js": SCRIPT.read_text(encoding="utf-8")}},
            {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "knee-ca", "labels": PURPOSE},
             "data": {"ca.pem": base64.b64decode(ca).decode()}},
            *network_policies(),
        ]:
            manifest["metadata"]["namespace"] = NAMESPACE
            ops.apply(manifest)

    def start(self, rate: int, duration: str, tag: str) -> str:
        """The Job for one rate, started and not awaited; its name."""
        ops = self.ops
        name = f"knee-{tag}-{rate}"
        ops.apply({"apiVersion": "v1", "kind": "Secret", "type": "Opaque",
                   "metadata": {"name": name, "namespace": NAMESPACE, "labels": PURPOSE},
                   "stringData": tokens(ops)})
        manifest = job(name, rate, duration, self.payers, self.cpu, f"{tag}-{rate}")
        manifest["metadata"]["namespace"] = NAMESPACE
        ops.apply(manifest)
        log(f"knee: {rate} bookings a second for {duration} ({name})")
        return name

    def finish(self, name: str, duration: str, rate: int | None = None) -> dict:
        """Waits for the Job, reads its summary from the log, removes its tokens; with `rate`, records the summary."""
        ops = self.ops
        ops.wait(f"the Job {name} has finished",
                 lambda: ops.kubectl("-n", NAMESPACE, "get", "job", name, "-o",
                                     "jsonpath={.status.succeeded}{.status.failed}") != "",
                 seconds(duration) + 900, every=15)
        text = ops.kubectl("-n", NAMESPACE, "logs", f"job/{name}", "--tail=-1",
                           dry="\n".join(["", BEGIN, '{"metrics": {}}', END, ""]))
        ops.kubectl("-n", NAMESPACE, "delete", "secret", name, "--ignore-not-found")
        data = summary(text)
        if rate is not None and not ops.dry_run:
            (self.out / f"knee-{rate}.json").write_text(json.dumps(data, indent=2), encoding="utf-8")
        return data

    def run(self, rate: int, duration: str, tag: str, record: bool = True) -> dict:
        return self.finish(self.start(rate, duration, tag), duration, rate if record else None)

    def drain(self, rate: int) -> None:
        ops = self.ops
        argv = [sys.executable, str(REPOSITORY / "benchmarks" / "drain.py"), "--json",
                str(self.out / f"drain-{rate}.json"), "--timeout", "600"]
        if ops.dry_run:
            ops.sh(argv)
            return
        result = subprocess.run(argv, capture_output=True, text=True, timeout=900, env=os.environ)
        (self.out / f"drain-{rate}.log").write_text(result.stdout + result.stderr, encoding="utf-8")

    def report(self) -> str:
        if self.ops.dry_run:
            return ""
        result = subprocess.run([sys.executable, str(REPOSITORY / "benchmarks" / "knee_report.py"), str(self.out)],
                                capture_output=True, text=True, timeout=120, check=True)
        (self.out / "knee.md").write_text(result.stdout, encoding="utf-8")
        return result.stdout

    def cleanup(self) -> None:
        selector = "freightflow.dev/purpose=load-generator"
        self.ops.kubectl("-n", NAMESPACE, "delete", "job,secret,configmap,networkpolicy", "-l", selector,
                         "--ignore-not-found", "--wait=false")


def kept_up(report: str, rate: int) -> bool | None:
    for line in report.splitlines():
        if line.startswith(f"| {rate} |"):
            return not line.rstrip().endswith("| no |")
    return None


def run_knee(ops: Ops, out: Path, rates: list[int], duration: str, payers: int, cpu: str, warmup: bool) -> dict:
    """The whole knee; returns the rates run and the report."""
    out.mkdir(parents=True, exist_ok=True)
    knee = Knee(ops, out, duration, payers, cpu)
    tag = os.environ.get("GITHUB_RUN_ID") or str(int(time.time()))
    done: list[int] = []
    report = ""
    try:
        knee.prepare()
        if warmup:
            # Warm-up, discarded: the JIT, the pools and the caches, not the system's capacity.
            knee.run(4, "1m", f"{tag}w", record=False)
        missed = 0
        for rate in rates:
            knee.run(rate, duration, tag)
            knee.drain(rate)
            report = knee.report()
            done.append(rate)
            if ops.dry_run:
                continue
            missed = missed + 1 if kept_up(report, rate) is False else 0
            # Two rates in a row that did not keep up: past the knee.
            if missed >= 2:
                break
    finally:
        knee.cleanup()
    if report:
        print(report)
    return {"rates": done, "report": report}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--target", choices=["kind", "staging"], required=True)
    parser.add_argument("--out", default="knee", help="the k6 summaries, the drains and knee.md")
    parser.add_argument("--rates", help="comma-separated offered rates (default: the laptop's steps)")
    parser.add_argument("--duration", default="2m", help="each rate's length, e.g. 2m or 30s")
    parser.add_argument("--payers", type=int, default=32, help="funded payer accounts per rate")
    parser.add_argument("--cpu", default="2", help="the Job's CPU request")
    parser.add_argument("--no-warmup", action="store_true")
    parser.add_argument("--dry-run", action="store_true", help="print every command; call nothing")
    args = parser.parse_args()
    rates = [int(rate) for rate in args.rates.split(",")] if args.rates else RATES
    if seconds(args.duration) > 240:
        # The Job's tokens are fetched when it starts and live 5 minutes (the realm's accessTokenLifespan); its
        # setup and the pod's start come first. Longer load is a chain of Jobs (chaos_cloud.with_load).
        sys.exit(f"cloud_knee: --duration {args.duration} outlives the Job's tokens; at most 4m")
    result = run_knee(Ops(args.target, args.dry_run), Path(args.out), rates, args.duration, args.payers, args.cpu,
                      warmup=not args.no_warmup)
    if not args.dry_run and not result["report"]:
        sys.exit("cloud_knee: no rate was measured")


if __name__ == "__main__":
    main()
