"""The laptop's alert rules and dashboards, copied into the cluster's chart (ADR 0065): one set of SLOs, alerts and
dashboards for compose and Kubernetes, never two that drift. A chart reads files only from its own directory, so the
copies live in deploy/charts/freightflow-observability/files and CI fails when they differ from infra/observability.

    python scripts/observability_assets.py            # copies
    python scripts/observability_assets.py --check    # fails if a copy is stale or missing (CI)

Standard library only.
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCES = {
    ROOT / "infra" / "observability" / "rules": ("*.yml", "rules"),
    ROOT / "infra" / "observability" / "grafana" / "dashboards": ("*.json", "dashboards"),
}
CHART_FILES = ROOT / "deploy" / "charts" / "freightflow-observability" / "files"


def pairs() -> list[tuple[Path, Path]]:
    result = []
    for source, (pattern, target) in SOURCES.items():
        for path in sorted(source.glob(pattern)):
            result.append((path, CHART_FILES / target / path.name))
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    stale = []
    expected = set()
    for source, copy in pairs():
        expected.add(copy)
        if args.check:
            if not copy.exists() or copy.read_bytes() != source.read_bytes():
                stale.append(str(copy.relative_to(ROOT)))
        else:
            copy.parent.mkdir(parents=True, exist_ok=True)
            copy.write_bytes(source.read_bytes())
    # A copy whose source was removed is stale too (adapter rules of the cluster's own are not copies).
    for target in ("rules", "dashboards"):
        for copy in sorted((CHART_FILES / target).glob("*")):
            if copy not in expected and copy.suffix in (".yml", ".json"):
                stale.append(f"{copy.relative_to(ROOT)} (no source)")
    if stale:
        print("stale, run python scripts/observability_assets.py:\n  " + "\n  ".join(stale))
        return 1
    print("copies match infra/observability" if args.check else f"copied {len(expected)} files")
    return 0


if __name__ == "__main__":
    sys.exit(main())
