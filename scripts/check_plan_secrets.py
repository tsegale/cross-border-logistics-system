"""No generated secret in OpenTofu's state (ADR 0064). Passwords are ephemeral resources written through write-only
arguments, so they reach Secrets Manager and ElastiCache and never the state or a plan. Two checks:

- the code: no managed `random_password` or `random_string` anywhere under infra/aws (an ephemeral one is the only
  kind allowed), run on every pull request;
- a plan (`tofu show -json staging.tfplan`): neither the state it was made from (`prior_state`) nor the state it would
  leave (`planned_values`) holds a random_password or random_string, or a value in an attribute that carries a secret
  (`secret_string`, `secret_binary`, `passwords`, `password`). Run by the plan job, which has the state.

    python scripts/check_plan_secrets.py --code infra/aws
    python scripts/check_plan_secrets.py --plan plan.json
    python scripts/check_plan_secrets.py --self-test

Standard library only. Prints resource addresses, never values.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

GENERATED = {"random_password", "random_string"}
SECRET_ATTRIBUTES = {"secret_string", "secret_binary", "passwords", "password"}
MANAGED = re.compile(r'^\s*resource\s+"(random_password|random_string)"\s+"([^"]+)"', re.M)


def in_code(root: Path) -> list[str]:
    problems = []
    for path in sorted(root.rglob("*.tf")):
        if ".terraform" in path.parts:
            continue
        for match in MANAGED.finditer(path.read_text(encoding="utf-8")):
            problems.append(f"{path}: resource \"{match[1]}\" \"{match[2]}\" keeps its result in the state; use ephemeral")
    return problems


def resources(module: dict | None):
    """Every resource of a state's module tree (root and children)."""
    if not module:
        return
    yield from module.get("resources", [])
    for child in module.get("child_modules", []):
        yield from resources(child)


def in_plan(plan: dict) -> list[str]:
    problems = []
    states = {
        "the state the plan read": (plan.get("prior_state") or {}).get("values", {}).get("root_module"),
        "the state the plan would leave": (plan.get("planned_values") or {}).get("root_module"),
    }
    for where, root in states.items():
        for resource in resources(root):
            if resource.get("mode") != "managed":
                continue
            if resource.get("type") in GENERATED:
                problems.append(f"{where}: {resource['address']} is a {resource['type']}")
            values = resource.get("values") or {}
            for attribute in SECRET_ATTRIBUTES & set(values):
                if values[attribute] not in (None, "", [], {}):
                    problems.append(f"{where}: {resource['address']}.{attribute} holds a value")
    return problems


def self_test() -> bool:
    def plan(*items: dict) -> dict:
        return {"prior_state": {"values": {"root_module": {"child_modules": [{"resources": list(items)}]}}},
                "planned_values": {"root_module": {"resources": []}}}

    secret_version = {"mode": "managed", "type": "aws_secretsmanager_secret_version",
                      "address": "module.app_secrets.aws_secretsmanager_secret_version.realm"}
    cases = [
        ("write-only secret versions", plan({**secret_version, "values": {"secret_string": None,
                                                                          "secret_string_wo_version": 1}}), 0),
        ("a managed random_password", plan({"mode": "managed", "type": "random_password",
                                            "address": "module.valkey.random_password.gateway", "values": {}}), 1),
        ("a secret_string in the state", plan({**secret_version, "values": {"secret_string": "x"}}), 1),
        ("an ElastiCache user's passwords", plan({"mode": "managed", "type": "aws_elasticache_user",
                                                  "address": "module.valkey.aws_elasticache_user.gateway",
                                                  "values": {"passwords": ["x"]}}), 1),
        ("a data source is not state of ours", plan({"mode": "data", "type": "random_password",
                                                     "address": "data.x", "values": {}}), 0),
    ]
    ok = True
    for label, candidate, expected in cases:
        got = len(in_plan(candidate))
        ok &= got == expected
        print(f"{'ok  ' if got == expected else 'FAIL'} {label}: {got} problem(s), expected {expected}")
    return ok


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--code", help="a directory of OpenTofu code")
    parser.add_argument("--plan", help="a plan as JSON (tofu show -json)")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        return 0 if self_test() else 1
    problems = []
    if args.code:
        problems += in_code(Path(args.code))
    if args.plan:
        problems += in_plan(json.loads(Path(args.plan).read_text(encoding="utf-8")))
    if not (args.code or args.plan):
        parser.error("--code, --plan or --self-test")
    for problem in problems:
        print(f"FAIL {problem}")
    print("no generated secret in the state" if not problems else f"{len(problems)} problem(s)")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
