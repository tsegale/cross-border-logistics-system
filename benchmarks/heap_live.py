"""Live heap of one service over a soak: does its live data grow? (Phase 8, notification-service's memory.)

Every --interval seconds, a class histogram of the service's JVM. `jcmd GC.class_histogram` runs a full GC first, so
its total is the live data at that moment; the heap used after that GC is the same number, and the sum over its
classes says what the live data is made of. The first and the last histogram are kept whole. At the end, the JVM's
GC log (the service writes one when JAVA_TOOL_OPTIONS asks, benchmarks/compose.soak.yml) is copied out, so the heap
after every collection, natural ones included, can be read beside the forced ones.

jcmd runs in a JDK container in the service's process namespace (benchmarks/jvm_attach.py).

    python3 benchmarks/heap_live.py --service notification-service --out benchmarks/out/soak/heap \\
        --stop-file "$RUNNER_TEMP/heap.stop"

Stops when the stop file appears; writes <out>/heap-live.json, histogram-first.txt, histogram-last.txt and gc.log.
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from jvm_attach import container, in_namespace  # noqa: E402

TOP = 25
ROW = re.compile(r"^\s*\d+:\s+(\d+)\s+(\d+)\s+(\S+)")
TOTAL = re.compile(r"^Total\s+(\d+)\s+(\d+)")
FILLERS = {"[Ljdk.internal.vm.FillerElement;", "jdk.internal.vm.FillerObject"}


def histogram(target: str) -> tuple[str, dict]:
    text = in_namespace(target, "jcmd", "1", "GC.class_histogram")
    classes = []
    total = None
    for line in text.splitlines():
        if row := ROW.match(line):
            classes.append({"class": row.group(3), "instances": int(row.group(1)), "bytes": int(row.group(2))})
        elif tot := TOTAL.match(line):
            total = {"instances": int(tot.group(1)), "bytes": int(tot.group(2))}
    if total is None:
        raise RuntimeError(f"no Total line in the histogram: {text[-300:]}")
    # The GC fills the unused ends of retired allocation buffers with filler arrays, which the histogram counts as
    # objects: they are not live data.
    filler = sum(row["bytes"] for row in classes if row["class"] in FILLERS)
    return text, {"live_bytes": total["bytes"] - filler, "filler_bytes": filler,
                  "live_instances": total["instances"], "top": classes[:TOP]}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--service", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--stop-file", required=True)
    parser.add_argument("--interval", type=int, default=600)
    parser.add_argument("--compose", default="docker compose -f docker-compose.yml -f benchmarks/compose.bench.yml "
                                             "-f benchmarks/compose.soak.yml")
    args = parser.parse_args()
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    stop = Path(args.stop_file)
    target = container(args.service, args.compose)
    started = time.monotonic()
    samples: list[dict] = []
    last_text = ""
    while True:
        at = datetime.now(timezone.utc).isoformat(timespec="seconds")
        try:
            text, sample = histogram(target)
            samples.append({"at": at, "minutes": round((time.monotonic() - started) / 60, 1), **sample})
            if len(samples) == 1:
                (out / "histogram-first.txt").write_text(text)
            last_text = text
            print(f"{at} live {sample['live_bytes'] / 2**20:.1f} MiB, {sample['live_instances']} objects", flush=True)
        except (RuntimeError, subprocess.TimeoutExpired) as failed:
            samples.append({"at": at, "error": str(failed)[-300:]})
            print(f"{at} histogram failed: {failed}", flush=True)
        (out / "heap-live.json").write_text(json.dumps({"service": args.service, "samples": samples}, indent=2))
        deadline = time.monotonic() + args.interval
        while time.monotonic() < deadline and not stop.exists():
            time.sleep(2)
        if stop.exists():
            break
    # One last histogram at the stop, so the last is the end of the soak, then the GC log.
    try:
        last_text, sample = histogram(target)
        samples.append({"at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
                        "minutes": round((time.monotonic() - started) / 60, 1), **sample})
    except (RuntimeError, subprocess.TimeoutExpired) as failed:
        print(f"the last histogram failed: {failed}", flush=True)
    (out / "histogram-last.txt").write_text(last_text)
    (out / "heap-live.json").write_text(json.dumps({"service": args.service, "samples": samples}, indent=2))
    try:
        (out / "gc.log").write_text(in_namespace(target, "cat", "/proc/1/root/tmp/gc.log"))
    except (RuntimeError, subprocess.TimeoutExpired) as failed:
        print(f"no GC log: {failed}", flush=True)


if __name__ == "__main__":
    main()
