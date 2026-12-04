"""An environment's aws.yaml from OpenTofu's outputs (ADR 0060): the addresses and identifiers the charts need that only
exist once the environment is applied, in one file every Application reads (deploy/argocd/<env>).

None of it is secret: hostnames inside the VPC, ARNs and the account ID in them (AWS: account IDs are not secret,
sensitive or confidential), the name of a Secrets Manager prefix. The secrets themselves stay in Secrets Manager.

    cd infra/aws/environments/staging && tofu output -json > /tmp/outputs.json
    python scripts/aws_values.py staging /tmp/outputs.json     # writes deploy/environments/staging/aws.yaml

Standard library only.
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DATABASES = ["banking", "logistics", "notification", "keycloak"]


def value(outputs: dict, name: str):
    if name not in outputs:
        raise SystemExit(f"aws_values: OpenTofu has no output {name!r}; was the environment applied?")
    return outputs[name]["value"]


def render(environment: str, outputs: dict) -> str:
    endpoints = value(outputs, "postgres_endpoints")
    masters = value(outputs, "postgres_master_secrets")
    lines = [
        f"# Written by scripts/aws_values.py from infra/aws/environments/{environment}'s outputs; do not edit by hand.",
        "# Addresses and identifiers only, no secret (ADR 0060).",
        # The AWS Load Balancer Controller's chart reads it at the top level.
        f"vpcId: {value(outputs, 'vpc_id')}",
        "aws:",
        "  enabled: true",
        f"  region: {value(outputs, 'region')}",
        f"  kmsKeyArn: {value(outputs, 'kms_key_arn')}",
        f"  clusterSecurityGroupId: {value(outputs, 'cluster_security_group_id')}",
        f"  certificateArn: {value(outputs, 'certificate_arn')}",
        f"  webAclArn: {value(outputs, 'web_acl_arn')}",
        f"  secretsPrefix: {value(outputs, 'secrets_prefix')}",
        "  postgres:",
    ]
    for db in DATABASES:
        host = endpoints[db].rsplit(":", 1)[0]
        lines.append(f"    {db}: {{ host: {host}, masterSecret: {masters[db]} }}")
    lines += [
        "  valkey:",
        f"    host: {value(outputs, 'valkey_endpoint')}",
        f"    secret: {value(outputs, 'valkey_gateway_secret')}",
        "",
    ]
    return "\n".join(lines)


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    environment, outputs_file = argv
    outputs = json.loads(Path(outputs_file).read_text(encoding="utf-8"))
    out = ROOT / "deploy" / "environments" / environment / "aws.yaml"
    out.write_text(render(environment, outputs), encoding="utf-8", newline="\n")
    print(out.relative_to(ROOT))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
