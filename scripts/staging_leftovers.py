#!/usr/bin/env python3
"""What a staging teardown left behind, against the table of what it may leave (ADR 0066, docs/deployment.md step 8).

Lists, in eu-central-1 and eu-west-1:
  - everything the Resource Groups Tagging API knows with the tag environment=<environment>;
  - every EC2 instance not terminated, every EBS volume, every network interface, every load balancer and every
    CloudWatch log group, tagged or not: the account is FreightFlow's alone, so after a teardown none is expected.
and fails on anything that is not an expected leftover:
  - recovery points that carry the environment's tags, in the locked vaults until their lifecycles end (ADR 0056);
  - a KMS key pending deletion, or one still encrypting a remaining vault of the environment;
  - RDS automated backups replicated to the backup region, until their retention ends;
  - a secret already scheduled for deletion.
What the standing root keeps (infra/aws/standing: the zone, the keys, the locked vaults, the secrets filled by hand)
carries environment=standing and is not listed.

Eventual consistency: the tagging API can still list a resource for a while after it is deleted, so an unexpected
finding is checked again every 60 s for up to --wait seconds before the check fails.

  python3 scripts/staging_leftovers.py [--environment staging] [--wait 600] [--report leftovers.md]
  python3 scripts/staging_leftovers.py --self-test
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import time
from dataclasses import dataclass
from typing import Callable

REGIONS = ["eu-central-1", "eu-west-1"]

Run = Callable[[list[str]], dict]


@dataclass(frozen=True)
class Finding:
    region: str
    kind: str
    identifier: str
    expected: bool
    reason: str


def aws(args: list[str]) -> dict:
    out = subprocess.run(["aws", *args, "--output", "json"], check=True, capture_output=True, text=True).stdout
    return json.loads(out) if out.strip() else {}


def vault_names(environment: str) -> set[str]:
    return {f"freightflow-{environment}-primary", f"freightflow-{environment}-copy"}


def classify_tagged(arn: str, environment: str, region: str, run: Run, vault_keys: set[str]) -> Finding:
    service = arn.split(":")[2]
    vault = re.search(r":backup-vault:(.+)$", arn)
    if vault:
        if vault.group(1) in vault_names(environment):
            return Finding(region, "backup vault", arn, True, "locked; deleted once its recovery points expire")
        return Finding(region, "backup vault", arn, False, "not one of the environment's vaults")
    if ":recovery-point:" in arn or ":snapshot:awsbackup:" in arn:
        return Finding(region, "recovery point", arn, True, "in a locked vault until its lifecycle ends")
    if service == "kms" and ":key/" in arn:
        state = run(["kms", "describe-key", "--region", region, "--key-id", arn])["KeyMetadata"]["KeyState"]
        if state == "PendingDeletion":
            return Finding(region, "KMS key", arn, True, "pending deletion, not billed")
        if arn in vault_keys:
            return Finding(region, "KMS key", arn, True, "encrypts a vault that remains")
        return Finding(region, "KMS key", arn, False, f"{state} and encrypting no remaining vault")
    if service == "rds" and ":auto-backup:" in arn:
        return Finding(region, "RDS automated backup", arn, True, "replicated backup, until its retention ends")
    if service == "secretsmanager":
        secret = run(["secretsmanager", "describe-secret", "--region", region, "--secret-id", arn])
        if secret.get("DeletedDate"):
            return Finding(region, "secret", arn, True, "scheduled for deletion")
        return Finding(region, "secret", arn, False, "not scheduled for deletion")
    return Finding(region, service, arn, False, "not an expected leftover")


def inventory(run: Run, environment: str, regions: list[str]) -> list[Finding]:
    findings: list[Finding] = []
    for region in regions:
        vaults = run(["backup", "list-backup-vaults", "--region", region]).get("BackupVaultList", [])
        vault_keys = {v.get("EncryptionKeyArn", "") for v in vaults if v["BackupVaultName"] in vault_names(environment)}

        tagged = run(["resourcegroupstaggingapi", "get-resources", "--region", region,
                      "--tag-filters", f"Key=environment,Values={environment}"]).get("ResourceTagMappingList", [])
        seen: set[str] = set()
        for resource in tagged:
            arn = resource["ResourceARN"]
            # Kinds listed below in full are judged there, once.
            if re.search(r":(instance|volume|network-interface)/|:loadbalancer/|:log-group:", arn):
                continue
            seen.add(arn)
            findings.append(classify_tagged(arn, environment, region, run, vault_keys))

        reservations = run(["ec2", "describe-instances", "--region", region, "--filters",
                            "Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down"])
        for reservation in reservations.get("Reservations", []):
            for instance in reservation["Instances"]:
                findings.append(Finding(region, "EC2 instance", instance["InstanceId"], False, instance["State"]["Name"]))
        for volume in run(["ec2", "describe-volumes", "--region", region]).get("Volumes", []):
            findings.append(Finding(region, "EBS volume", volume["VolumeId"], False, volume["State"]))
        for eni in run(["ec2", "describe-network-interfaces", "--region", region]).get("NetworkInterfaces", []):
            findings.append(Finding(region, "network interface", eni["NetworkInterfaceId"], False,
                                    eni.get("Description") or eni["Status"]))
        for lb in run(["elbv2", "describe-load-balancers", "--region", region]).get("LoadBalancers", []):
            findings.append(Finding(region, "load balancer", lb["LoadBalancerArn"], False, lb["State"]["Code"]))
        for group in run(["logs", "describe-log-groups", "--region", region]).get("logGroups", []):
            findings.append(Finding(region, "log group", group["logGroupName"], False, "log groups are all destroyed"))
    return findings


def report(findings: list[Finding]) -> str:
    lines = ["| Region | Kind | Identifier | Verdict |", "| --- | --- | --- | --- |"]
    for f in sorted(findings, key=lambda f: (f.expected, f.region, f.kind, f.identifier)):
        lines.append(f"| {f.region} | {f.kind} | `{f.identifier}` | {'expected' if f.expected else 'UNEXPECTED'}: {f.reason} |")
    if not findings:
        lines.append("| | | nothing | |")
    return "\n".join(lines)


def check(run: Run, environment: str, regions: list[str], wait: int, sleep: Callable[[float], None]) -> tuple[bool, list[Finding]]:
    deadline = wait
    while True:
        findings = inventory(run, environment, regions)
        unexpected = [f for f in findings if not f.expected]
        if not unexpected or deadline <= 0:
            return not unexpected, findings
        print(f"{len(unexpected)} unexpected, checking again in 60 s (up to {deadline} s more)", file=sys.stderr)
        sleep(60)
        deadline -= 60


# --- self-test: the check must fail on what it is meant to catch ----------------------------------------------------

def fake(account: dict) -> Run:
    def run(args: list[str]) -> dict:
        service, op = args[0], args[1]
        region = args[args.index("--region") + 1]
        state = account.get(region, {})
        if (service, op) == ("backup", "list-backup-vaults"):
            return {"BackupVaultList": state.get("vaults", [])}
        if (service, op) == ("resourcegroupstaggingapi", "get-resources"):
            return {"ResourceTagMappingList": [{"ResourceARN": a} for a in state.get("tagged", [])]}
        if (service, op) == ("kms", "describe-key"):
            key = args[args.index("--key-id") + 1]
            return {"KeyMetadata": {"KeyState": state["keys"][key]}}
        if (service, op) == ("secretsmanager", "describe-secret"):
            secret = args[args.index("--secret-id") + 1]
            return state["secrets"][secret]
        if (service, op) == ("ec2", "describe-instances"):
            return {"Reservations": [{"Instances": state.get("instances", [])}]}
        if (service, op) == ("ec2", "describe-volumes"):
            return {"Volumes": state.get("volumes", [])}
        if (service, op) == ("ec2", "describe-network-interfaces"):
            return {"NetworkInterfaces": state.get("enis", [])}
        if (service, op) == ("elbv2", "describe-load-balancers"):
            return {"LoadBalancers": state.get("lbs", [])}
        if (service, op) == ("logs", "describe-log-groups"):
            return {"logGroups": state.get("log_groups", [])}
        raise AssertionError(f"unexpected call {args}")
    return run


def self_test() -> int:
    a = "111122223333"
    key = f"arn:aws:kms:eu-central-1:{a}:key/1111"
    clean = {
        "eu-central-1": {
            "vaults": [{"BackupVaultName": "freightflow-staging-primary", "EncryptionKeyArn": key}],
            "tagged": [
                f"arn:aws:backup:eu-central-1:{a}:backup-vault:freightflow-staging-primary",
                f"arn:aws:backup:eu-central-1:{a}:recovery-point:continuous:db-abc-1234",
                key,
                f"arn:aws:kms:eu-central-1:{a}:key/2222",
                f"arn:aws:secretsmanager:eu-central-1:{a}:secret:rds!db-1-abc",
            ],
            "keys": {key: "Enabled", f"arn:aws:kms:eu-central-1:{a}:key/2222": "PendingDeletion"},
            "secrets": {f"arn:aws:secretsmanager:eu-central-1:{a}:secret:rds!db-1-abc": {"DeletedDate": "2026-12-08"}},
        },
        "eu-west-1": {
            "tagged": [f"arn:aws:rds:eu-west-1:{a}:auto-backup:ab-xyz",
                       f"arn:aws:rds:eu-west-1:{a}:snapshot:awsbackup:job-1"],
        },
    }
    cases: list[tuple[str, dict, bool]] = [("only expected leftovers", clean, True)]

    def variant(region: str, **extra) -> dict:
        account = json.loads(json.dumps(clean))
        for k, v in extra.items():
            if isinstance(v, dict):
                account[region].setdefault(k, {}).update(v)
            else:
                account[region][k] = account[region].get(k, []) + v
        return account

    cases += [
        ("a volume a claim left", variant("eu-central-1", volumes=[{"VolumeId": "vol-1", "State": "available"}]), False),
        ("a Karpenter node still running", variant("eu-central-1", instances=[{"InstanceId": "i-1", "State": {"Name": "running"}}]), False),
        ("an ENI in the backup region", variant("eu-west-1", enis=[{"NetworkInterfaceId": "eni-1", "Status": "available"}]), False),
        ("a load balancer", variant("eu-central-1", lbs=[{"LoadBalancerArn": "arn:lb", "State": {"Code": "active"}}]), False),
        ("EKS's recreated log group", variant("eu-central-1", log_groups=[{"logGroupName": "/aws/eks/freightflow-staging/cluster"}]), False),
        ("an enabled key with no vault", variant("eu-central-1", tagged=[f"arn:aws:kms:eu-central-1:{a}:key/3333"],
                                                 keys={f"arn:aws:kms:eu-central-1:{a}:key/3333": "Enabled"}), False),
        ("a live secret", variant("eu-central-1", tagged=[f"arn:aws:secretsmanager:eu-central-1:{a}:secret:freightflow/staging/db/banking-x"],
                                  secrets={f"arn:aws:secretsmanager:eu-central-1:{a}:secret:freightflow/staging/db/banking-x": {}}), False),
        ("a tagged RDS instance", variant("eu-central-1", tagged=[f"arn:aws:rds:eu-central-1:{a}:db:freightflow-staging-banking"]), False),
        ("another vault", variant("eu-central-1", tagged=[f"arn:aws:backup:eu-central-1:{a}:backup-vault:other"]), False),
    ]
    failed = 0
    for name, account, want in cases:
        ok, findings = check(fake(account), "staging", REGIONS, wait=0, sleep=lambda s: None)
        if ok != want:
            failed += 1
            print(f"FAIL {name}: passed={ok}, wanted {want}\n{report(findings)}")
        else:
            print(f"ok   {name}")
    # A finding that clears within the wait passes.
    calls = {"n": 0}
    base = fake(variant("eu-central-1", volumes=[{"VolumeId": "vol-1", "State": "deleting"}]))
    after = fake(clean)

    def eventually(args: list[str]) -> dict:
        if args[:2] == ["backup", "list-backup-vaults"] and args[args.index("--region") + 1] == REGIONS[0]:
            calls["n"] += 1
        return (base if calls["n"] <= 1 else after)(args)

    ok, _ = check(eventually, "staging", REGIONS, wait=120, sleep=lambda s: None)
    print(("ok   " if ok else "FAIL ") + "a volume gone on the second look")
    failed += 0 if ok else 1
    return 1 if failed else 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--environment", default="staging")
    parser.add_argument("--wait", type=int, default=600, help="seconds to keep checking unexpected findings")
    parser.add_argument("--report", help="write the table here as Markdown")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args(argv)
    if args.self_test:
        return self_test()
    ok, findings = check(aws, args.environment, REGIONS, args.wait, time.sleep)
    table = report(findings)
    print(table)
    if args.report:
        with open(args.report, "w", encoding="utf-8") as f:
            f.write(table + "\n")
    print("leftover check: " + ("passed" if ok else "FAILED, see UNEXPECTED above"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
