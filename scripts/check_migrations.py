"""Migrations follow expand and contract (ADR 0062): during a rolling update the previous release keeps running beside
the new schema, so a migration may only add what the previous release ignores. Compared with a base revision:

- a migration already on the base is never edited, renamed or deleted (CLAUDE.md: add a new one);
- a new migration that drops, renames or retypes a table or column, makes a column NOT NULL, or adds a NOT NULL
  column without a default is a *contract* step. It is refused unless the statement is preceded by
  `-- contract: <why>; expanded in V<n>`, naming the expand migration, which must already be on the base: the
  release that stopped using the old shape has shipped before the shape is removed. A flagged statement the previous
  release provably tolerates (a varchar widened) says so instead: `-- compatible: <why>`, read in review.

    python scripts/check_migrations.py --base origin/main
    python scripts/check_migrations.py --self-test

Standard library only.
"""
from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MIGRATIONS = re.compile(r"^(?P<service>[a-z-]+)/src/main/resources/db/migration/(?P<name>V(?P<version>\d+)__[^/]+\.sql)$")

# Each: what it does, and a pattern over one statement (comments removed, whitespace collapsed, upper case).
CONTRACT = [
    ("drops a table", re.compile(r"\bDROP\s+TABLE\b")),
    ("drops a view", re.compile(r"\bDROP\s+(MATERIALIZED\s+)?VIEW\b")),
    ("drops a column",
     re.compile(r"\bALTER\s+TABLE\b.*\bDROP\s+(COLUMN\s+)?(IF\s+EXISTS\s+)?(?!CONSTRAINT\b|DEFAULT\b|NOT\s+NULL\b)\w+")),
    ("renames a table or column", re.compile(r"\bALTER\s+TABLE\b.*\bRENAME\b")),
    ("changes a column's type", re.compile(r"\bALTER\s+(COLUMN\s+)?\w+\s+(SET\s+DATA\s+)?TYPE\b")),
    ("makes a column NOT NULL", re.compile(r"\bALTER\s+(COLUMN\s+)?\w+\s+SET\s+NOT\s+NULL\b")),
    ("adds a NOT NULL column without a default",
     re.compile(r"\bADD\s+(COLUMN\s+)?(IF\s+NOT\s+EXISTS\s+)?(?!CONSTRAINT\b)\w+\s+(?:(?!\bDEFAULT\b)[^,])*"
                r"\bNOT\s+NULL\b(?:(?!\bDEFAULT\b)[^,])*$")),
]
CONTRACT_NOTE = re.compile(r"--\s*contract:\s*(?P<why>[^;\n]+);\s*expanded in V(?P<version>\d+)", re.IGNORECASE)
COMPATIBLE_NOTE = re.compile(r"--\s*compatible:\s*\S", re.IGNORECASE)


def statements(sql: str) -> list[tuple[str, str]]:
    """(statement, the comment lines just before it); the statement normalised for matching."""
    result, comments, current = [], [], []
    for line in sql.splitlines():
        stripped = line.strip()
        if stripped.startswith("--") and not current:
            comments.append(stripped)
            continue
        code = re.sub(r"--.*$", "", line)
        if code.strip():
            current.append(code)
        if code.rstrip().endswith(";"):
            result.append((" ".join(" ".join(current).split()).upper(), "\n".join(comments)))
            current, comments = [], []
        elif not stripped and not current:
            comments = []
    if current:
        result.append((" ".join(" ".join(current).split()).upper(), "\n".join(comments)))
    return result


def problems_in(name: str, sql: str, released: set[int]) -> list[str]:
    found = []
    for statement, comments in statements(sql):
        for what, pattern in CONTRACT:
            # ADD COLUMN a ..., ADD COLUMN b ...: each clause is judged on its own.
            parts = statement.split(",") if what.startswith("adds") else [statement]
            if not any(pattern.search(part) for part in parts):
                continue
            if COMPATIBLE_NOTE.search(comments):
                continue
            note = CONTRACT_NOTE.search(comments)
            if not note:
                found.append(f"{name}: {what} without '-- contract: <why>; expanded in V<n>': {statement[:120]}")
            elif int(note["version"]) not in released:
                found.append(f"{name}: {what}, but its expand migration V{note['version']} is not released yet")
    return found


def git(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["git", *args], cwd=ROOT, capture_output=True, text=True)


def check(base: str) -> list[str]:
    diff = git("diff", "--name-status", "--find-renames", f"{base}...HEAD")
    if diff.returncode:
        raise SystemExit(f"check_migrations: cannot compare with {base}: {diff.stderr.strip()}")
    problems = []
    for line in diff.stdout.splitlines():
        status, *paths = line.split("\t")
        match = MIGRATIONS.match(paths[0])
        if not match:
            continue
        if status[0] != "A":
            problems.append(f"{paths[0]}: a released migration is never changed ({status[0]}); add a new one")
            continue
        # The service's migrations on the base; none there (a new service) means nothing is released yet.
        listing = git("ls-tree", "--name-only", f"{base}:{match['service']}/src/main/resources/db/migration").stdout
        released = {int(m["version"]) for p in listing.splitlines() if (m := re.match(r"V(?P<version>\d+)__", p))}
        problems += problems_in(paths[0], (ROOT / paths[0]).read_text(encoding="utf-8"), released)
    return problems


def self_test() -> bool:
    released = {1, 2, 3}
    cases = [
        ("expand: a nullable column", "ALTER TABLE shipment ADD COLUMN carrier_ref text;", 0),
        ("expand: NOT NULL with a default", "ALTER TABLE shipment ADD COLUMN priority int NOT NULL DEFAULT 0;", 0),
        ("expand: a table, NOT NULL inside it", "CREATE TABLE x (id uuid PRIMARY KEY, n int NOT NULL);", 0),
        ("expand: drop a constraint", "ALTER TABLE x DROP CONSTRAINT x_n_check;", 0),
        ("expand: drop a default", "ALTER TABLE x ALTER COLUMN n DROP DEFAULT;", 0),
        ("expand: a check constraint naming NOT NULL",
         "ALTER TABLE x ADD CONSTRAINT x_c CHECK (a IS NULL OR b IS NOT NULL);", 0),
        ("contract unannotated: drop column", "ALTER TABLE shipment DROP COLUMN legacy;", 1),
        ("contract unannotated: rename", "ALTER TABLE shipment RENAME COLUMN a TO b;", 1),
        ("contract unannotated: type", "ALTER TABLE shipment ALTER COLUMN amount TYPE numeric(19,4);", 1),
        ("contract unannotated: set not null", "ALTER TABLE shipment ALTER COLUMN a SET NOT NULL;", 1),
        ("contract unannotated: NOT NULL, no default", "ALTER TABLE shipment ADD COLUMN a text NOT NULL;", 1),
        ("contract unannotated: drop table", "DROP TABLE legacy;", 1),
        ("contract annotated, expand released",
         "-- contract: the old release stopped reading legacy; expanded in V3\nALTER TABLE s DROP COLUMN legacy;", 0),
        ("contract annotated, expand not released",
         "-- contract: not yet; expanded in V4\nALTER TABLE s DROP COLUMN legacy;", 1),
        ("the note covers the next statement only",
         "-- contract: gone; expanded in V2\nALTER TABLE s DROP COLUMN a;\n\nALTER TABLE s DROP COLUMN b;", 1),
        ("flagged but compatible, with its reason",
         "-- compatible: widened from varchar(16), every old value fits\nALTER TABLE x ALTER COLUMN k TYPE varchar(32);",
         0),
    ]
    ok = True
    for label, sql, expected in cases:
        got = len(problems_in("V9__case.sql", sql, released))
        ok &= got == expected
        print(f"{'ok  ' if got == expected else 'FAIL'} {label}: {got} problem(s), expected {expected}")
    return ok


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base", help="git revision to compare against, e.g. origin/main")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        return 0 if self_test() else 1
    if not args.base:
        parser.error("--base is required")
    problems = check(args.base)
    for problem in problems:
        print(problem)
    print(f"migrations against {args.base}: {'OK' if not problems else f'{len(problems)} problem(s)'}")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
