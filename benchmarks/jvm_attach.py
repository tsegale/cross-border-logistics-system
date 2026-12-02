"""jcmd and the JDK tools against a service's JVM in the running stack (heap_live.py, profile_jvm.py).

The runtime images are JREs, without jcmd or jfr. A JDK container shares the service's process namespace and runs
as the service's user and group (the kernel lets a process look into another only when both match), so it reaches
the JVM's attach socket and its files through /proc/1/root. The service keeps its read-only root, dropped
capabilities and no-new-privileges.
"""
from __future__ import annotations

import re
import subprocess
from contextlib import contextmanager
from pathlib import Path

REPOSITORY = Path(__file__).resolve().parent.parent
# The JDK the service images are built with (each service's Dockerfile), pinned the same way.
JDK = "maven:3.10.2-eclipse-temurin-21@sha256:451c216d03f7cb0a0a26f61bb037fe24dcebaf6aa4e3168789911619ff9aaea0"
COMPOSE = "docker compose -f docker-compose.yml -f benchmarks/compose.bench.yml"


def container(service: str, compose: str = COMPOSE) -> str:
    out = subprocess.run([*compose.split(), "ps", "-q", service], capture_output=True, text=True, check=True,
                         cwd=REPOSITORY).stdout.strip()
    if not out:
        raise SystemExit(f"{service} is not running")
    return out


def owner(target: str) -> str:
    """uid:gid of the target's PID 1, read from inside it."""
    ids = subprocess.run(["docker", "exec", target, "sh", "-c", "echo $(id -u):$(id -g)"], capture_output=True,
                         text=True, check=True).stdout.strip()
    if not re.fullmatch(r"\d+:\d+", ids):
        raise SystemExit(f"cannot read the user of {target}: {ids!r}")
    return ids


def in_namespace(target: str, *command: str, binary: bool = False, timeout: int = 300) -> str | bytes:
    """A command in a JDK container sharing the target's process namespace, as the service's user and group."""
    result = subprocess.run(["docker", "run", "--rm", f"--pid=container:{target}", "--user", owner(target),
                             "--cap-drop", "ALL", "--security-opt", "no-new-privileges:true", "--network", "none",
                             "--entrypoint", command[0], JDK, *command[1:]],
                            capture_output=True, text=not binary, timeout=timeout)
    if result.returncode != 0:
        err = result.stderr if not binary else result.stderr.decode(errors="replace")
        out = result.stdout if not binary else ""
        raise RuntimeError(f"{' '.join(command)}: {(out + err).strip()[-500:]}")
    return result.stdout


def jdk_tool(mount: Path, *command: str, timeout: int = 600) -> str:
    """A JDK tool (jfr) on files in a host directory, mounted at /data."""
    result = subprocess.run(["docker", "run", "--rm", "--network", "none", "-v", f"{mount.resolve()}:/data",
                             "--entrypoint", command[0], JDK, *command[1:]],
                            capture_output=True, text=True, timeout=timeout)
    if result.returncode != 0:
        raise RuntimeError(f"{' '.join(command)}: {(result.stdout + result.stderr).strip()[-500:]}")
    return result.stdout


@contextmanager
def jdk_stream(mount: Path, *command: str):
    """A JDK tool's output line by line, for output too large to hold (jfr print of a whole recording)."""
    process = subprocess.Popen(["docker", "run", "--rm", "--network", "none", "-v", f"{mount.resolve()}:/data",
                                "--entrypoint", command[0], JDK, *command[1:]],
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        yield process.stdout
    finally:
        process.stdout.close()
        stderr = process.stderr.read()
        if process.wait() != 0:
            raise RuntimeError(f"{' '.join(command)}: {stderr.strip()[-500:]}")
