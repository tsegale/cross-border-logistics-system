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
import re
import subprocess
import sys
import time
from collections import Counter, defaultdict
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from jvm_attach import COMPOSE, container, in_namespace, jdk_stream, jdk_tool  # noqa: E402

VIEWS = ["hot-methods", "thread-cpu-load", "contention-by-site", "socket-reads-by-host", "latencies-by-type",
         "container-cpu-usage", "container-cpu-throttling", "gc-pauses"]
OURS = "com.freightflow."
NAME = "freightflow-profile"
TOP = 12


def pool(thread: str) -> str:
    """A thread's pool: its name without the numbers that tell the threads of one pool apart."""
    return re.sub(r"\d+", "N", thread or "?")


def frame_name(line: str) -> str:
    """`com.example.Type.method(String, int) line: 12`, or without the line, -> `com.example.Type.method`."""
    return line.split("(", 1)[0].strip()


def first_ours(frames: list[str]) -> str:
    for name in frames:
        if name.startswith(OURS):
            return name[len(OURS):]
    return "(none of ours)"


def duration_ms(text: str) -> float:
    """jfr print's durations: `21.5 ms`, `1.02 s`, `350 us`, `1 m 0 s`."""
    units = {"ns": 1e-6, "us": 1e-3, "ms": 1.0, "s": 1000.0, "m": 60000.0, "min": 60000.0, "h": 3600000.0}
    return sum(float(value) * units[unit] for value, unit in re.findall(r"([\d.]+)\s*(ns|us|ms|min|m|s|h)\b", text))


def thread_name(text: str) -> str:
    match = re.search(r'"([^"]*)"', text)
    return match.group(1) if match else "?"


def events(out: Path, recording: str):
    """Each event of jfr print's text output as (type, thread, duration ms, frames), read as jfr writes it: a
    recording's JSON can run to gigabytes, more than a runner can hold beside the stack. The text leaves out frames of
    hidden classes (lambda forms), so a hottest leaf can name the frame below one; the counts and times are the same."""
    kinds = "jdk.ExecutionSample,jdk.ThreadPark,jdk.JavaMonitorEnter,jdk.SocketRead"
    with jdk_stream(out, "jfr", "print", "--stack-depth", "48", "--events", kinds, f"/data/{recording}") as lines:
        kind = thread = None
        ms = 0.0
        frames: list[str] = []
        in_stack = False
        for raw in lines:
            line = raw.strip()
            if re.fullmatch(r"jdk\.\w+ \{", line):
                kind, thread, ms, frames, in_stack = line.split()[0], "?", 0.0, [], False
            elif kind is None:
                continue
            elif line == "}" and not in_stack:
                yield kind, thread, ms, frames
                kind = None
            elif in_stack:
                if line == "]":
                    in_stack = False
                elif line != "...":
                    frames.append(frame_name(line))
            elif line.startswith("stackTrace = ["):
                in_stack = True
            elif line.startswith(("sampledThread =", "eventThread =")):
                thread = thread_name(line)
            elif line.startswith("duration ="):
                ms = duration_ms(line.split("=", 1)[1])


def pools(out: Path, recording: str) -> str:
    samples: Counter = Counter()
    samples_at: dict[str, Counter] = defaultdict(Counter)
    leaves: dict[str, Counter] = defaultdict(Counter)
    waits: dict[str, Counter] = defaultdict(Counter)  # "pool, kind" -> first-ours -> ms
    waited: Counter = Counter()
    for kind, thread, ms, frames in events(out, recording):
        group = pool(thread)
        if kind == "jdk.ExecutionSample":
            samples[group] += 1
            samples_at[group][first_ours(frames)] += 1
            if frames:
                leaves[group][frames[0]] += 1
        else:
            key = f"{group}, " + {"jdk.ThreadPark": "parked", "jdk.JavaMonitorEnter": "monitor",
                                  "jdk.SocketRead": "socket read"}[kind]
            waits[key][first_ours(frames)] += ms
            waited[key] += ms
    total = sum(samples.values()) or 1
    lines = ["### Execution samples by pool", "", "| Pool | Samples | Share | Where in our code (top 3) | Hottest leaf |",
             "| --- | ---: | ---: | --- | --- |"]
    for group, count in samples.most_common(TOP):
        where = "; ".join(f"{site} {n}" for site, n in samples_at[group].most_common(3))
        leaf = leaves[group].most_common(1)[0][0] if leaves[group] else ""
        lines.append(f"| {group} | {count} | {100 * count / total:.1f} % | {where} | {leaf} |")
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
