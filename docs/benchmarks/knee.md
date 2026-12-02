# The knee: how many bookings a second the stack keeps up with

The highest booking rate the whole stack sustains, gateway to ledger: accepted within the booking SLO and paid as fast
as it is accepted. Method in ADR 0045; k6 script `benchmarks/k6/booking_knee.js`, table by
`benchmarks/knee_report.py`, run by `.github/workflows/resilience.yml` (suite `knee`).

Each rate is offered for 2 minutes at a constant arrival rate (an open model: k6 does not slow down when the stack
does), after a discarded minute at 4/s. A booking is a quote, then `POST /api/v1/shipments`, paid by 32 funded
accounts in turn. The booking budget is raised for the run (`benchmarks/compose.bench.yml`). A rate keeps up when:
- p95 of the booking is within the 500 ms booking SLO (docs/slo.md);
- at most 0.5 % of bookings fail, and k6 dropped none;
- payment kept pace: when the rate ends, at most five seconds of its bookings are still waiting for payment. After
  each rate the stack drains (`benchmarks/drain.py`), so the next starts from an empty backlog.

## Three runs on one model, and what tops out payment (Phase 8)

The knee repeated three times in parallel, each on its own runner (`knee_runs=3`), all three on the same model:
AMD EPYC 9V74, 4 vCPUs, 15,983 MiB. Run 46968948937, with the gateway's bounded upstream pool (ADR 0049):

| Run | 96/s p95 ms | 96/s kept up | 128/s p95 ms | Waiting for payment after 128/s | Paid a second at 128/s | Knee |
| ---: | ---: | --- | ---: | ---: | ---: | ---: |
| 1 | 115.9 | yes | 171.5 | 4,591 | 89.7 | 96 |
| 2 | 83.5 | yes | 219.6 | 3,584 | 98.1 | 96 |
| 3 | 179.7 | yes | 170.0 | 4,793 | 88.1 | 96 |

- **The knee is 96 bookings a second on this model, in all three runs**: median 96, no spread at the rates the
  workflow offers (96, then 128). The finer measure is how fast payment went at 128/s, from the backlog left when
  the rate ended: median 89.7 a second, from 88.1 to 98.1. At 128/s every booking was still accepted within the SLO;
  payment is what falls behind.
- **This model is slower than the Intel Xeon 6975P-C** of run 46585661050 (knee 128), so compare knees only within
  one model. The workflow writes the model into each artifact's `runner.txt`.
- **Before the bounded pool** (run 46926926898, the same model): the same knee in all three runs, payment at 128/s
  119.3, 90.5 and 112.9 a second. At 192/s the gateway ran out of heap in all three (ADR 0049).
- **At 192/s the gateway now refuses what it cannot pass on**: 12,690, 5,994 and 8,126 bookings got 503
  `upstream-busy` after its 1 s acquire timeout (every failure was that 503, none a 504 or a dropped connection), and
  the gateway's heap peaked at 128 to 132 MiB of 179. Run 46955121665's first runner was an Intel Xeon 6975P-C and
  failed bookings from 64/s (10, then 397 at 96/s), but the k6 script did not yet count failures by status, and its
  two other runners were lost ("The hosted runner lost communication with the server", most likely the profiler
  parsing 1.4 GB of JFR JSON, since streamed). Those failures are unexplained; the next run on that model will say.

### Where payment's time goes at 192/s

JFR in logistics-service and banking-service for 115 s of 192/s (`benchmarks/profile_jvm.py`; settings `default`:
samples every 20 ms, waits over 20 ms), in each run. Run 2:

| Threads | Waiting on | Thread-seconds |
| --- | --- | ---: |
| logistics request threads (bookings) | a database connection (`HikariPool`, 32 connections) | 1,264 |
| logistics request threads | the log appender's lock (Logback, console) | 361 |
| payment relay (8 threads) | banking's answer | 210 |
| payment relay | idle between waves and rounds | 176 |
| payment relay | a database connection | 136 |

- **The runner's CPU is the ceiling.** The containers averaged 338 to 357 % of the 4 vCPUs during 192/s, and k6
  runs on the same machine. logistics-service took 1.2 to 1.5 vCPUs, 86 to 88 % of its samples in request threads
  accepting bookings; the payment relay's threads took 4 to 6 %. logistics-db averaged about 50 % of a vCPU and
  banking-service about 50 %: neither is saturated, and banking's request threads mostly wait for work.
- **Bookings and payments share logistics' 32 database connections**, and on a CPU-bound host bookings win: the
  relay's scheduler waited in `PaymentCommandRelay.round` 110 of the 115 s (rounds back to back), and its threads
  waited for a connection about two thirds as long as for banking's answer.
- **Recorded, not changed.** The cheap changes the profile points at make threads wait less, not the host faster:
  a relay batch that is a multiple of its 8 threads (20 now leaves a wave half empty, part of the 176 s idle), an
  asynchronous log appender (the 361 s), a database pool for the relay apart from the requests'. On 4 shared vCPUs
  each would move CPU from accepting bookings to paying them, which shows as a different split of the same
  ceiling. Where it matters in production is a bigger host per service, measured by the same knee.
- Before the bounded pool, 41 % of logistics' request-thread CPU went to TLS handshakes with the gateway
  (ADR 0049); with connections reused, the request threads' waits on the shared `SecureRandom` (TLS, UUIDv7 ids,
  Hibernate's) fell from 1,182 s in the first run before the change to 45 s in run 2 after it.

## Run 46585661050

GitHub-hosted runner: Intel Xeon 6975P-C, 4 vCPUs, 15,701 MiB, shared by every container and k6.

| Offered /s | Accepted | Failed | Dropped by k6 | p50 ms | p95 ms | p99 ms | Waiting for payment at the end | Paid up in s | Keeps up |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| 8 | 960 | 0 | 0 | 13.3 | 22.7 | 34.3 | 0 | 0 | yes |
| 16 | 1,921 | 0 | 0 | 8.2 | 15.3 | 25.2 | 3 | 6 | yes |
| 32 | 3,841 | 0 | 0 | 6.6 | 17.6 | 31.4 | 0 | 0 | yes |
| 64 | 7,681 | 0 | 0 | 6.1 | 21.2 | 34.1 | 29 | 6 | yes |
| 96 | 11,521 | 0 | 0 | 6.2 | 31.6 | 59.4 | 12 | 6 | yes |
| 128 | 15,361 | 0 | 0 | 9.2 | 42.4 | 78.6 | 0 | 0 | yes |
| 192 | 23,041 | 0 | 0 | 28.4 | 106.4 | 303.6 | 6,313 | 29 | no |
| 256 | 30,721 | 0 | 0 | 53.4 | 200.0 | 529.7 | 18,321 | 82 | no |

- **The knee is 128 bookings a second.** At 192/s every booking was still accepted inside the SLO, but 6,313 were
  waiting for payment when the rate ended: about 139 a second were paid while 192 arrived. At 256/s, about 103 a
  second, the payment path slowing as the gateway took more of the CPU.
- **The backlog clears.** With nothing new arriving, the stack paid about 220 a second: 6,313 in 29 s, 18,321 in
  82 s. No booking failed and none was lost.
- **The auditor found every invariant held** after the run: both services, the captures of each against the other's,
  and every event on every topic.

### Memory under overload

Peaks over the run (`benchmarks/memory_peaks.py`), resident meaning cgroup anon plus shmem (ADR 0029):

| Container | Resident peak MiB | Limit MiB | Resident of limit |
| --- | ---: | ---: | ---: |
| keycloak | 607 | 704 | 86 % |
| logistics-service | 585 | 704 | 83 % |
| banking-service | 481 | 640 | 75 % |
| api-gateway | 372 | 512 | 73 % |
| notification-service | 309 | 448 | 69 % |
| logistics-db | 156 | 192 | 81 % |
| banking-db | 136 | 192 | 71 % |

No container was OOM-killed or restarted. logistics-db reached 98 % of its limit in Docker's usage, which counts the
page cache the kernel gives back; resident it stayed at 81 %. Serial GC spent 11.7 s in pauses in logistics-service
and 11.1 s in the gateway over the 20-minute run, longest pause 279 ms.

## What the earlier runs measured, and why the knee moved

The first runs judged only what the gateway accepted:

| Run | Runner | Highest rate accepted within the SLO | First rate that was not |
| --- | --- | ---: | ---: |
| 46553004013 | Intel Xeon 6975P-C, 4 vCPUs, 15,701 MiB | 256 | 384 |
| 46565629806 | Intel Xeon Platinum 8573C, 4 vCPUs, 15,982 MiB | 192 | 256 |
| 46576356045 | AMD EPYC 7763, 4 vCPUs, 15,983 MiB | 192 | 256 |

Run 46576356045 was the first to wait for the backlog to drain before the auditor. 87,265 bookings were waiting for
payment, paid at a steady 200 every 5.5 s, and 24,105 were still waiting after 30 minutes. The payment relay sent one
batch of 20 per 500 ms run: payments were capped at 40 a second, whatever banking could take, while the gateway
accepted five times as many. Every booking was accepted, and almost none paid on time.

The relay now runs rounds while each claims a full batch and banking answers every command, as the event relay does
(`PaymentCommandRelay.relayDue`, ADR 0045), and a rate keeps up only if payment keeps pace. Those two changes are the
difference between 256 a second accepted and 128 a second accepted and paid, on the same model of runner.

## Reproduce

    docker compose -f docker-compose.yml -f benchmarks/compose.bench.yml up -d --wait
    k6 run -e RATE=128 -e DURATION=2m -e SUMMARY_FILE=out/knee-128.json benchmarks/k6/booking_knee.js
    # optional, beside one rate: JFR in the services and docker stats
    python benchmarks/profile_jvm.py --out out/profile-192 --seconds 115 logistics-service banking-service
    python benchmarks/drain.py --json out/drain-128.json
    python benchmarks/knee_report.py out

k6 needs the tokens the workflow passes (`scripts/token.sh`); see the workflow's knee job.
