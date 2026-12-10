# 49. A bounded connection pool at the edge

Date: 2026-12-02 · Status: Accepted · Amends ADR 0015 (edge policy) · Measured under ADR 0045

## Context
Phase 8 repeated the knee three times on one runner model (AMD EPYC 9V74, 4 vCPUs, run 46926926898) and profiled
logistics-service and banking-service with JFR at 192 bookings a second. All three runs ended the same way: about
75 s into 192/s the gateway logged `Upstream timeout` for bookings, then Redis timeouts in the rate limiter, then
`Terminating due to java.lang.OutOfMemoryError: Java heap space` (exit 3, `ExitOnOutOfMemoryError`). k6 counted
6,635 to 7,756 failed bookings and up to 15,907 it could not start, and the auditor could not get a token afterwards.

The profile says why. 41 % of the CPU samples in logistics' request threads were TLS handshakes
(`SecureNioChannel.tasks`, P-256 arithmetic), already 42 % in the first 10 s of 192/s, before any timeout, against 9 %
in banking. The request threads also waited 1,180 s in total on the JVM's shared `SecureRandom`, mostly inside
handshakes. The gateway was opening a new mutual-TLS connection to logistics for every request in flight:
Spring Cloud Gateway's upstream pool defaults to `elastic`, which `HttpClientFactory` builds with
`maxConnections(Integer.MAX_VALUE)`. As logistics slowed, more requests were in flight, so more connections and
handshakes, so logistics slowed further, and every connection and waiting request sat in the gateway's 179 MiB heap.

## Sources, checked 2026-12-02
- Spring Cloud Gateway 5.1.0 (the jar the gateway builds with): `spring-configuration-metadata.json` gives
  `httpclient.pool.type` the default `elastic`; `HttpClientFactory.buildConnectionProvider` (read with `javap`) builds
  `elastic` with `maxConnections(Integer.MAX_VALUE)` and `fixed` with `maxConnections(max-connections)`,
  `pendingAcquireMaxCount(-1)` and `pendingAcquireTimeout(acquire-timeout)`, and applies `max-idle-time` and `metrics`.
- reactor-netty-core 1.3.8: the pool's exceptions are `PoolAcquireTimeoutException` and
  `PoolAcquirePendingLimitException` in the shaded package `reactor.netty.internal.shaded.reactor.pool`; the first
  extends `java.util.concurrent.TimeoutException`.
- Reactor Netty reference guide, HTTP client, Connection Pool: limits apply per remote host (host and port). Read
  through a summary of the page, not verbatim; the gateway's routes each go to one host, which is the case
  `PoolLimitsTest` covers.
- Tomcat (the services): `keep-alive-timeout` is 20 s in each service's `application.yml`.

## Decision
- **`pool.type: fixed`, 64 connections per service** (`GATEWAY_POOL_MAX_CONNECTIONS`). Twice logistics' database pool
  (32), so a service is never short of work the database could do, and about six times the concurrency the edge
  needs at 128 bookings a second (two upstream requests per booking at a p99 under 80 ms on the Intel runner).
- **`acquire-timeout: 1000` ms** (`GATEWAY_POOL_ACQUIRE_TIMEOUT_MS`). A request that finds every connection busy
  waits at most 1 s, then gets **503 `upstream-busy`** with `Retry-After: 1`. It was never sent, so a retry, with
  the same `Idempotency-Key` or without one, cannot apply anything twice. `GatewayProblemHandler` matches the two
  pool exceptions by class name before the generic timeout, which would otherwise have answered 504
  `upstream-timeout` ("may still have been applied") for a request that never left the gateway.
- **`max-idle-time: 15s`**, below the services' 20 s keep-alive, so the gateway does not send on a connection the
  service is closing (a POST is not retried at the edge, ADR 0015).
- **`max-life-time: 15s`** (added 2026-12-10). The idle limit does nothing for a connection in steady use: the gateway
  kept one to a pod that was stopping and could send a booking on it as the pod closed it. A node drained during a
  rollout on kind failed 1 of 1,442 bookings with 500 `internal-error` (run 48539623383), the answer
  `GatewayProblemHandlerTest` got from such a close; that run kept no logs, so the cause is inferred. A stopping
  service pod now serves for 25 s (`preStopSeconds`), longer than any connection lives. A close without an answer is
  now 502 `upstream-error`, which asks for a resend with the same `Idempotency-Key`. The cost is at most 64 handshakes
  every 15 s per service and gateway; the knee has not been measured again with it. The same drain in the next run
  (48548972786) failed none of 1,442.
- **Pool metrics on** (`reactor.netty.connection.provider.*`): active, idle and pending connections per service.

## Measured
Run 46968948937, three runners of the same model as the failing runs (AMD EPYC 9V74): the knee unchanged at 96 a
second in all three, and at 192/s the gateway stayed up, refusing 5,994 to 12,690 bookings with 503
`upstream-busy` (every failed booking), heap peak 128 to 132 MiB of 179 (docs/benchmarks/knee.md).

## Consequences
- Overload at the edge becomes fast 503s with a Retry-After instead of a growing pile of connections, handshakes and
  heap. What the stack can do, it still does: the pool is far larger than the concurrency it needs below the knee.
- A burst above 64 concurrent requests per service waits up to 1 s at the gateway. Raise the bound with the service's
  database pool and threads, not alone.
- reactor-netty could rename its shaded exceptions; `PoolLimitsTest` saturates a real pool and fails if the 503
  becomes a 504.
- The services' own `SecureRandom` contention (UUIDv7 generation, Hibernate's, TLS) remains; with connections
  reused it is small, and it is recorded in docs/benchmarks/knee.md rather than changed.
