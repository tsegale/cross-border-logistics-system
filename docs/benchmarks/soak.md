# Soak: two hours of steady bookings

What hours of ordinary traffic do to the stack: latency drifting, memory climbing, bookings left unsettled. Method in
ADR 0045; script `benchmarks/soak.py`, run by `.github/workflows/resilience.yml` (suite `soak`).

## Run 46553004013

GitHub-hosted runner: Intel Xeon 6975P-C, 4 vCPUs, 15,701 MiB. The default stack with the benchmark overrides
(`benchmarks/compose.bench.yml`), at the memory limits of ADR 0029's Phase 7 section.

5 bookings a second for 2 hours, through the gateway: a quote, then `POST /api/v1/shipments`, each paid by a hold
in banking. The rate is far below the knee (128 a second accepted and paid, [knee.md](knee.md)), so what changes over the two
hours is the system, not the load.

| 10-minute window | Offered | Failed | p50 ms | p95 ms | p99 ms |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 3,000 | 0 | 21.3 | 44.3 | 77.3 |
| 2 | 3,000 | 0 | 16.5 | 22.7 | 29.3 |
| 3 | 3,000 | 0 | 14.9 | 20.7 | 27.5 |
| 4 | 3,000 | 0 | 15.0 | 20.3 | 25.7 |
| 5 | 3,000 | 0 | 15.2 | 20.3 | 25.2 |
| 6 | 3,000 | 0 | 15.2 | 20.7 | 26.9 |
| 7 | 3,000 | 0 | 15.4 | 20.8 | 26.5 |
| 8 | 3,000 | 0 | 15.6 | 20.8 | 27.1 |
| 9 | 3,000 | 0 | 13.2 | 18.8 | 23.7 |
| 10 | 3,000 | 0 | 15.2 | 20.4 | 25.6 |
| 11 | 3,000 | 0 | 14.8 | 20.0 | 26.4 |
| 12 | 3,000 | 0 | 15.0 | 20.3 | 25.9 |

- **36,000 bookings, none failed, every one booked.** At the end, none of the last 500 was left unsettled.
- **Latency did not drift.** After the first window (the JIT still warming), p95 stayed between 18.8 and 22.7 ms and
  p99 between 23.7 and 29.3 ms. The booking SLO is p95 under 500 ms (docs/slo.md).
- **The auditor found every invariant held.** 36,000 holds and 72,000 shipment events were read back from their
  topics: no gap, no event out of order, no redelivery.

### Memory

Docker's usage per container every minute (it counts active page cache), the mean of minutes 10 to 20 against the
last 10 minutes:

| Container | Minutes 10 to 20 MiB | Last 10 minutes MiB | Limit MiB |
| --- | ---: | ---: | ---: |
| keycloak | 572 | 585 | 704 |
| logistics-service | 509 | 536 | 704 |
| banking-service | 468 | 484 | 640 |
| kafka | 343 | 443 | 640 |
| notification-service | 334 | 385 | 448 |
| api-gateway | 318 | 332 | 512 |
| objectstore | 163 | 195 | 512 |
| banking-db | 105 | 135 | 192 |
| logistics-db | 116 | 132 | 192 |
| notification-db | 73 | 59 | 128 |
| mailpit | 39 | 41 | 48 |

- **Most of it levels off.** Kafka's grew from 343 to about 440 MiB in the first 50 minutes, then held within 4 MiB;
  that is its log segments in the page cache. banking-service, logistics-service, the gateway and Keycloak gain less
  than 15 MiB after their first 25 minutes. The databases go up and down with the page cache: logistics-db and
  notification-db both spiked at about minute 72 (to 179 and 120 MiB) and came back down within ten minutes.
- **notification-service climbed throughout**, from 337 MiB at minute 12 to 384 MiB at the end, about 0.4 MiB a
  minute. Its committed heap peaked at 151 MiB of its 157 MiB maximum (35 % of 448), so heap growing to its maximum
  accounts for most of the climb. [Run 46926267431](#run-46926267431-notification-services-live-heap) shows the
  live data does not grow and why the committed heap does.
- **Resident peaks** (cgroup anon plus shmem, `benchmarks/memory_peaks.py`): every JVM stayed under 90 % of its
  limit (notification-service 85 %, logistics 84 %, banking 75 %, gateway 64 %). Mailpit reached 90 % of its 48 MiB
  holding the 36,000 emails the soak caused; it is the development inbox, not a production component.

| JVM | Heap used peak MiB | Heap committed peak MiB | Non-heap peak MiB | GC pauses | GC total s | Longest pause ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| api-gateway | 72 | 104 | 160 | 1,402 | 2.10 | 113 |
| banking-service | 117 | 164 | 240 | 418 | 1.65 | 201 |
| logistics-service | 174 | 197 | 264 | 1,120 | 8.11 | 254 |
| notification-service | 118 | 151 | 177 | 2,508 | 7.17 | 176 |

Serial GC spent between 1.65 and 8.11 s in pauses over 7,400 s: at most 0.11 % of the time.

## Run 46926267431: notification-service's live heap

The same soak (5 bookings a second for 2 hours, the same runner model: Intel Xeon 6975P-C, 4 vCPUs, 15,701 MiB),
36,000 bookings again, none failed. Besides it, `benchmarks/heap_live.py` took a class histogram of
notification-service every 10 minutes (`jcmd GC.class_histogram` runs a full GC first, so its total is the live
data) and the JVM logged every collection (`benchmarks/compose.soak.yml`).

Heap after each full GC (the GC log; the forced ones are the histograms):

| Seconds | Cause | Before MiB | After MiB | Committed MiB |
| ---: | --- | ---: | ---: | ---: |
| 2 to 8 | Metadata GC Threshold (3, startup) | 16 to 41 | 11 to 32 | 87 |
| 31 | histogram | 53 | 40 | 98 |
| 304 | CodeCache GC Threshold | 60 | 44 | 108 |
| 632 to 1,833 | histogram (3) | 48 to 71 | 43 to 44 | 108 |
| 2,433 to 7,350 | histogram (10) | 48 to 77 | 42 to 46 | 112 |

- **The live data does not grow.** After the startup GCs it stays between 42 and 46 MiB for two hours, with no
  trend: 44 MiB at minute 10, 43 at minute 120. The first histogram (31 s) held 42.8 MB of objects, the last
  (122 minutes) 41.9 MB. Its total says 46.0 MB, but 4.0 MB of that is the GC's filler arrays
  (`jdk.internal.vm.FillerElement`, the unused ends of retired allocation buffers), which are not objects;
  `heap_live.py` now subtracts them.
- **What grew between the two histograms is bounded.** Micrometer's `Meter$Id` went from 1,037 to 2,065,
  `ImmutableTag` from 1,918 to 5,496 and Kafka's `SampledStat$Sample` from 1,068 to 2,074. The counts are the same
  at minute 17 of a shorter run (46921713547) as at minute 122 here, and Kafka's metrics (`KafkaMetric`, 1,934, and
  `Sensor`, 674) did not change at all: each Kafka stat fills its second sample window, and meters are registered
  on their first use. java.lang.reflect objects fell (`Method` from 18,416 to 5,090) as startup's reflection data
  was released.
- **Why the container's memory rises.** Without a full GC, Serial GC grows the old generation to hold what young
  collections promote rather than collect it: the committed heap climbs towards its maximum (157 MiB, 35 % of 448),
  and the old generation fills with dead objects that only a full GC would find. In run 46553004013 no full GC ran
  after startup and the committed heap reached 151 MiB, which is the 0.4 MiB a minute; it stops at the maximum,
  and ADR 0029 sizes notification-service with the whole maximum heap in it. Here, each histogram's full GC
  compacted the old generation, the committed heap stopped at 112 MiB by minute 40, and Docker's usage went from
  335 MiB at minute 8 to 344 MiB at the end. Resident peak 340 MiB, 76 % of the limit (85 % in run 46553004013).

Nothing to fix: no leak, and the rise is the heap growing to the size it was given.

## Reproduce

    docker compose -f docker-compose.yml -f benchmarks/compose.bench.yml -f benchmarks/compose.soak.yml up -d --wait
    python benchmarks/memory_peaks.py --stop-file memory.stop --json memory-peaks.json > memory-peaks.md &
    python benchmarks/heap_live.py --service notification-service --out heap --stop-file heap.stop &
    python benchmarks/soak.py --rate 5 --hours 2 --json soak.json
    touch memory.stop heap.stop

`benchmarks/compose.soak.yml` adds notification-service's GC log. Without it, `heap_live.py` still takes the
histograms; it only has no GC log to copy.
