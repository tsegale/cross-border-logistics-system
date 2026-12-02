# 55. The rate limiter on ElastiCache for Valkey

Date: 2026-12-03 · Status: Accepted · Phase 8, section 1 · Builds on ADR 0017 (fail closed)

## Context
The gateway's per-caller token buckets live in Redis (Spring Cloud Gateway's `RedisRateLimiter`, a Lua script). Money
routes fail closed (ADR 0017): with the limiter's Redis unreachable, bookings and transfers are refused with 503. So
the store's availability is the booking SLO's, and Phase 7 deferred it as a single point of failure.

## Sources, checked 2026-12-03
- Valkey on GitHub: BSD-3-Clause, latest 9.2.1. Redis on GitHub: from Redis 8 a choice of RSALv2, SSPLv1 or AGPLv3
  (the laptop uses Redis 8 under the AGPLv3, ADR 0017).
- ElastiCache Developer Guide, supported versions: Valkey 9.1 (newest), 9.0, 8.2, 8.1, 8.0, 7.2.6.
- ElastiCache, automatic failover: the replica with the least lag is promoted; writes resume "typically just a few
  seconds" after promotion; the primary endpoint's DNS name stays the same.
- ElastiCache, in-transit encryption: TLS with `TransitEncryptionEnabled`, minimum TLS 1.2, AUTH; "ElastiCache does
  not support mTLS".
- AWS Price List API, eu-central-1, per node-hour: cache.t4g.small Valkey 0.0288 (Redis OSS 0.036), cache.t4g.medium
  Valkey 0.0576.
- `valkey/valkey:9.1-alpine` (Docker Hub, linux/amd64 and arm64) ships `redis-server` and `redis-cli` as links to the
  Valkey binaries and runs as 999:1000, as `infra/redis/start.sh` and the gateway's tests expect.

## Decision
- **ElastiCache for Valkey 9.1**, a replication group with a primary and one replica in another zone, Multi-AZ with
  automatic failover, cache.t4g.small in staging (the limiter holds a few keys per caller), encrypted at rest with
  the environment's key, TLS in transit, an AUTH user for the gateway whose password is in Secrets Manager.
- **Why Valkey, not ElastiCache's Redis OSS**: the open licence, a fifth cheaper per node, and the same protocol
  and Lua. CI proves the last point: the gateway's rate-limit tests (`RateLimitTest`, `RateLimitRedisDownTest`,
  `CarrierWebhookLimitsTest`) also run on Valkey 9.1 on every pull request (`-Dfreightflow.test.redis-image`).
- **Why not Redis on EKS**: replication and failover in-cluster means Sentinel or an operator we run, for a store
  whose loss refuses every booking; ElastiCache's failover is AWS's and keeps the endpoint.
- **Not mutual TLS.** ElastiCache cannot ask for a client certificate, so this one hop departs from ADR 0040: the
  gateway verifies the server's certificate by name (Amazon's CA, which the JVM trusts) and authenticates with its
  AUTH user over TLS; the security group admits only the cluster.

## Consequences
- **What a failover costs.** For its duration every booking and transfer is refused with 503 `rate-limiter-
  unavailable` and `Retry-After: 1` (fail closed, ADR 0017). AWS describes the write gap as a few seconds; section 5
  measures it under load (refused bookings counted), and the SLO's error budget has to hold it.
- The laptop keeps Redis 8 with mutual TLS; only the cloud runs Valkey, and CI tests the limiter on both.
