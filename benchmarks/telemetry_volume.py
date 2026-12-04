#!/usr/bin/env python3
"""How much telemetry the stack produces, measured from its own Prometheus (ADR 0065): the inputs of the cloud
observability decision, which prices metrics per sample ingested and stores logs and traces by the byte.

After a workload (the CI job runs the demo seed, the smoke test and one booking's trace), it asks Prometheus for:

- active series, in total and per scrape job (the head block's series);
- samples ingested per second, averaged over the last five minutes, and what that makes in a 30-day month;
- the bytes Loki and Tempo received, when Prometheus scrapes them.

Writes JSON and prints Markdown, naming the machine it ran on.

    python3 benchmarks/telemetry_volume.py --json out/telemetry.json      # Prometheus on 127.0.0.1:9090

Standard library only.
"""
from __future__ import annotations

import argparse
import json
import os
import platform
import urllib.parse
import urllib.request
from pathlib import Path

PROMETHEUS = os.environ.get("PROMETHEUS_URL", "http://127.0.0.1:9090")
MONTH = 30 * 24 * 3600


def query(expression: str) -> list[dict]:
    url = f"{PROMETHEUS}/api/v1/query?{urllib.parse.urlencode({'query': expression})}"
    with urllib.request.urlopen(url, timeout=30) as response:
        body = json.load(response)
    if body.get("status") != "success":
        raise SystemExit(f"telemetry_volume: {expression}: {body}")
    return body["data"]["result"]


def scalar(expression: str) -> float | None:
    result = query(expression)
    return float(result[0]["value"][1]) if result else None


def machine() -> str:
    model = ""
    try:
        for line in Path("/proc/cpuinfo").read_text().splitlines():
            if line.startswith("model name"):
                model = line.split(":", 1)[1].strip()
                break
    except OSError:
        model = platform.processor()
    return f"{model or platform.machine()}, {os.cpu_count()} vCPUs"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--json", required=True)
    args = parser.parse_args()

    series = scalar("prometheus_tsdb_head_series")
    per_second = scalar("rate(prometheus_tsdb_head_samples_appended_total[5m])")
    by_job = {r["metric"].get("job", "(remote write)"): int(float(r["value"][1]))
              for r in query('count by (job) ({__name__=~".+"})')}
    loki = scalar("sum(rate(loki_distributor_bytes_received_total[5m]))")
    tempo = scalar("sum(rate(tempo_distributor_bytes_received_total[5m]))")
    result = {
        "machine": machine(),
        "active_series": series,
        "samples_per_second": per_second,
        "samples_per_month": per_second * MONTH if per_second is not None else None,
        "series_by_job": dict(sorted(by_job.items(), key=lambda item: -item[1])),
        "loki_bytes_per_second": loki,
        "tempo_bytes_per_second": tempo,
    }
    Path(args.json).write_text(json.dumps(result, indent=2), encoding="utf-8")

    print(f"Measured on {result['machine']}, after the demo seed, the smoke test and one traced booking.")
    print()
    print("| What | Value |")
    print("| --- | --- |")
    print(f"| Active series | {series:,.0f} |" if series is not None else "| Active series | n/a |")
    if per_second is not None:
        print(f"| Samples ingested per second (5 min) | {per_second:,.1f} |")
        print(f"| Samples per 30-day month at that rate | {per_second * MONTH:,.0f} |")
    for name, value in (("Loki", loki), ("Tempo", tempo)):
        if value is not None:
            print(f"| {name} bytes received per second (5 min) | {value:,.0f} |")
    print()
    print("| Scrape job | Series |")
    print("| --- | --- |")
    for job, count in result["series_by_job"].items():
        print(f"| {job} | {count:,} |")


if __name__ == "__main__":
    main()
