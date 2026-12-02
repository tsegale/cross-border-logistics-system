"""Profiles services' JVMs with JFR while a load runs (Phase 8: what tops out the payment path at the knee).

For --seconds, a JFR recording (settings=default: execution samples every 20 ms, parks, monitor waits and socket
reads over 20 ms) in each service, and `docker stats` for every container every 10 s. Then each recording is copied
out (and deleted from the service's tmpfs, which counts against its memory limit) and summarised:

- JDK 21's views: hot-methods, thread-cpu-load, contention-by-site, socket-reads-by-host, latencies-by-type,
  container-cpu-usage, container-cpu-throttling, gc-pauses;
- where each thread pool spends its time: execution samples, and the time parked, waiting on a monitor and reading a
  socket, by pool (a thread's name without its number) and by the first frame of our own code in the stack.

    python3 benchmarks/profile_jvm.py --out benchmarks/out/knee/profile-192 --seconds 120 \\
        logistics-service banking-service

Writes <out>/<service>.jfr, <service>-views.txt, <service>-pools.md, <out>/docker-stats.txt and <out>/summary.md.
jcmd and jfr run in a JDK container (benchmarks/jvm_attach.py).
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import time
from collections import Counter, defaultdict
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from jvm_attach import COMPOSE, container, in_namespace, jdk_tool  # noqa: E402

VIEWS = ["hot-methods", "thread-cpu-load", "contention-by-site", "socket-reads-by-host", "latencies-by-type",
         "container-cpu-usage", "container-cpu-throttling", "gc-pauses"]
OURS = "com.freightflow."
NAME = "freightflow-profile"
TOP = 12


def pool(thread: str) -> str:
    """A thread's pool: its name without the numbers that tell the threads of one pool apart."""
    return re.sub(r"\d+", "N", thread or "?")


def frame_name(frame: dict) -> str:
    method = frame.get("method", {})
    owner = str(method.get("type", {}).get("name", "?")).replace("/", ".")
    return f"{owner}.{method.get('name', '?')}"


def first_ours(frames: list[dict]) -> str:
    for frame in frames:
        name = frame_name(frame)
        if name.startswith(OURS):
            return name[len(OURS):]
    return "(none of ours)"


def duration_ms(value) -> float:
    """jfr print --json writes durations as ISO-8601 (PT0.0215S) or as nanoseconds."""
    if isinstance(value, (int, float)):
        return value / 1e6
    match = re.fullmatch(r"PT(?:(\d+)H)?(?:(\d+)M)?(?:([\d.]+)S)?", str(value))
    if not match:
        return 0.0
    hours, minutes, seconds = (float(group) if group else 0.0 for group in match.groups())
    return (hours * 3600 + minutes * 60 + seconds) * 1000


def pools(out: Path, recording: str) -> str:
    events = "jdk.ExecutionSample,jdk.ThreadPark,jdk.JavaMonitorEnter,jdk.SocketRead"
    raw = jdk_tool(out, "jfr", "print", "--json", "--stack-depth", "48", "--events", events, f"/data/{recording}")
    data = json.loads(raw)["recording"]["events"]
    samples: Counter = Counter()
    samples_at: dict[str, Counter] = defaultdict(Counter)
    leaves: dict[str, Counter] = defaultdict(Counter)
    waits: dict[str, Counter] = defaultdict(Counter)  # (pool, kind) -> first-ours -> ms
    waited: Counter = Counter()
    for event in data:
        values = event["values"]
        frames = (values.get("stackTrace") or {}).get("frames") or []
        if event["type"] == "jdk.ExecutionSample":
            thread = pool((values.get("sampledThread") or {}).get("javaName"))
            samples[thread] += 1
            samples_at[thread][first_ours(frames)] += 1
            if frames:
                leaves[thread][frame_name(frames[0])] += 1
        else:
            thread = pool((values.get("eventThread") or {}).get("javaName"))
            kind = {"jdk.ThreadPark": "parked", "jdk.JavaMonitorEnter": "monitor",
                    "jdk.SocketRead": "socket read"}[event["type"]]
            ms = duration_ms(values.get("duration"))
            waits[f"{thread}, {kind}"][first_ours(frames)] += ms
            waited[f"{thread}, {kind}"] += ms
    total = sum(samples.values()) or 1
    lines = ["### Execution samples by pool", "", "| Pool | Samples | Share | Where in our code (top 3) | Hottest leaf |",
             "| --- | ---: | ---: | --- | --- |"]
    for thread, count in samples.most_common(TOP):
        where = "; ".join(f"{site} {n}" for site, n in samples_at[thread].most_common(3))
        leaf = leaves[thread].most_common(1)[0][0] if leaves[thread] else ""
        lines.append(f"| {thread} | {count} | {100 * count / total:.1f} % | {where} | {leaf} |")
    lines += ["", "### Waiting over 20 ms, by pool and kind", "",
              "| Pool, kind | Total s | Where in our code (top 3, s) |", "| --- | ---: | --- |"]
    for key, ms in waited.most_common(TOP):
        where = "; ".join(f"{site} {v / 1000:.1f}" for site, v in waits[key].most_common(3))
        lines.append(f"| {key} | {ms / 1000:.1f} | {where} |")
    return "\n".join(lines) + "\n"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("services", nargs="+")
    parser.add_argument("--out", required=True)
    parser.add_argument("--seconds", type=int, default=120)
    parser.add_argument("--compose", default=COMPOSE)
    args = parser.parse_args()
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    targets = {service: container(service, args.compose) for service in args.services}
    for service, target in targets.items():
        in_namespace(target, "jcmd", "1", "JFR.start", f"name={NAME}", "settings=default")
    started = time.monotonic()
    with (out / "docker-stats.txt").open("w") as stats:
        while time.monotonic() - started < args.seconds:
            stats.write(f"# {datetime.now(timezone.utc).isoformat(timespec='seconds')}\n")
            stats.write(subprocess.run(["docker", "stats", "--no-stream", "--format",
                                        "{{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}"],
                                       capture_output=True, text=True).stdout)
            stats.flush()
            time.sleep(max(0.0, 10 - (time.monotonic() - started) % 10))
    summary = [f"# JFR over {args.seconds} s", ""]
    for service, target in targets.items():
        inside = f"/tmp/{NAME}.jfr"
        in_namespace(target, "jcmd", "1", "JFR.dump", f"name={NAME}", f"filename={inside}")
        in_namespace(target, "jcmd", "1", "JFR.stop", f"name={NAME}")
        (out / f"{service}.jfr").write_bytes(in_namespace(target, "cat", f"/proc/1/root{inside}", binary=True))
        in_namespace(target, "rm", "-f", f"/proc/1/root{inside}")
        views = []
        for view in VIEWS:
            try:
                views.append(jdk_tool(out, "jfr", "view", "--width", "200", view, f"/data/{service}.jfr"))
            except RuntimeError as failed:
                views.append(f"{view}: {failed}\n")
        (out / f"{service}-views.txt").write_text("\n".join(views))
        table = pools(out, f"{service}.jfr")
        (out / f"{service}-pools.md").write_text(table)
        summary += [f"## {service}", "", table]
    (out / "summary.md").write_text("\n".join(summary))
    print("\n".join(summary))


if __name__ == "__main__":
    main()
