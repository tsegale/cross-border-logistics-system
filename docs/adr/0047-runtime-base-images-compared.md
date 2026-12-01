# 47. Runtime base images compared: Alpine stays

Date: 2026-12-01 · Status: Accepted · Builds on ADR 0029 (memory budgets), ADR 0043 (signed images)

## Context
Every service runs on `eclipse-temurin:21-jre-alpine`, pinned by digest. The Phase 7 brief asks whether a distroless
or a chiselled base would be better, measured and recorded in an ADR. A smaller base is often assumed to be a safer
one. That holds only if the scanner can see what is in it.

## Sources, checked 2026-11-30
- `gcr.io/distroless/java21-debian12:nonroot` (github.com/GoogleContainerTools/distroless): Debian 12, OpenJDK 21,
  no shell, no package manager.
- `ubuntu/jre:21-24.04_stable` (Canonical's chiselled JRE, hub.docker.com/r/ubuntu/jre): Ubuntu 24.04 cut down with
  Chisel to the JRE's own files, no shell. Chisel records its slices in `/var/lib/db/chisel`, not in dpkg's database.
- Trivy 0.76.1, pinned by digest in `benchmarks/base_images.py`, vulnerability scanner only, every package listed.

## How it was measured
`benchmarks/base_images.py` builds banking-service three times from the same build stage, so the jars are
identical, and changes only the runtime base (`benchmarks/base-images/Dockerfile.{distroless,chiselled}`). Per base:
- the image size;
- Trivy's findings by severity, the OS packages apart from the application's jars, and how many have a fix;
- three times in the default stack in place of banking-service: Spring's own startup time, the container's memory
  after a minute, and a call through the gateway (`GET /api/v1/approvals` as an operator).

Resilience run 46523449308, job "Runtime bases compared", on a GitHub-hosted runner: AMD EPYC 9V74, 4 vCPUs,
15,983 MiB; banking then had a 512m limit and a heap of 45 % of it (ADR 0029 has since changed both, for every
base alike).

| Base | Image | OS packages Trivy found | OS findings (with a fix) | Jar findings (with a fix) | Startup, median of 3 | Memory after 60 s | Served |
| --- | ---: | ---: | --- | --- | ---: | ---: | --- |
| Alpine 3.24.4, Temurin 21 JRE (today's) | 315 MB | 78 | 4 medium (4) | 3 high, 2 medium, 1 low (all) | 11.9 s | 393 to 394 MiB | 3 of 3 |
| Distroless, Debian 12.13 | 291 MB | 20 | 2 critical, 17 high, 67 medium, 29 low, 7 unknown (1 critical, 10 high, 26 medium, 4 low, 3 unknown) | the same | 11.9 s | 414 to 417 MiB | 3 of 3 |
| Chiselled, Ubuntu 24.04 | 254 MB | **0** | none found | 3 high, 3 medium, 1 low (all) | 11.2 s | 416 to 431 MiB | 3 of 3 |

MB as Docker reports an image's size; startup is Spring's "Started ... in" line, three runs each: Alpine 12.4, 11.8,
11.9 s; distroless 11.9, 10.9, 12.0 s; chiselled 11.8, 11.2, 10.4 s.

## Decision
**Alpine stays**, for every service.
- **Its findings are few and all fixable.** Four medium findings in the OS, each with a fix, against distroless's
  two critical and seventeen high, ten of them with a fix that its image had not taken yet.
- **Chiselled's zero is a blind spot, not a result.** Trivy found no OS packages at all in it: it reads dpkg's
  database, and Chisel writes its own manifest instead. Its glibc, zlib and the JRE's native libraries are there and
  unscanned. An image whose contents CI cannot see cannot be held to ADR 0043's gate, which fails a build on a fixable
  critical finding.
- **Nothing else separates them.** Startup times overlap within a second across the three runs. Alpine used 20 to
  38 MiB less after a minute. The 61 MB chiselled saves is pulled once per host.
- **The shell is used.** Compose passes each JVM's options through `JAVA_OPTS`, which the entrypoint reads, and the
  healthchecks call `curl`. Without a shell the options move to `JDK_JAVA_OPTIONS` and the healthchecks to a Java
  probe, as Keycloak's already is. That change would buy little while the scanner cannot see the chiselled image.

## Consequences
- **The jars' findings are the same on every base**, so a base change cannot fix them; dependency updates can. They
  were Kafka's compression codecs, which kafka-clients brought in at fixable versions: lz4-java 1.11.2
  (CVE-2026-106451) and snappy-java 1.1.10.7 (CVE-2026-108106, CVE-2026-93451). The three Kafka services now pin
  1.11.4 and 1.1.10.9. CI lists each image's fixable HIGH findings without failing on them (ci.yml, "List HIGH
  findings with a fix"), and still fails on a fixable critical one.
- **The shell and `curl` stay in the images.** They are an attacker's tools after a compromise, which the
  containers' read-only root filesystems, dropped capabilities and non-root user (ADR 0041) constrain.
- **To revisit** when Trivy reads Chisel's manifest, or when a Java healthcheck replaces `curl` in every service.
  `benchmarks/base_images.py` reruns the comparison: `--suites base-images` on the Resilience workflow.
