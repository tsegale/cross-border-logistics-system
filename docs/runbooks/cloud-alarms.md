# Runbook: CloudWatch alarms (AWS environments)

What only AWS sees, alarmed in CloudWatch (`infra/aws/modules/alarms`, ADR 0065) and mailed through the environment's
`<name>-alerts` SNS topic. The services' own alerts (SLOs, outboxes, ledger) come from Prometheus with their own
runbooks; these alarms cover the managed parts no pod can measure. Each mail names the alarm; find it below.

## RDS: `<instance>-cpu`, `-freeable-memory`, `-free-storage`, `-connections`

1. **Which database**: the instance is `freightflow-<env>-<database>`. Open its Performance Insights (7 days kept).
2. **CPU or memory**: the top SQL in Performance Insights. A query the outbox relays or the invariant auditor run
   (ADR 0044) after a burst is expected and passes; one that stays is a missing index or a plan change: compare with
   the query's plan on the laptop (`EXPLAIN ANALYZE`).
3. **Free storage**: storage autoscaling grows the volume up to `max_storage_gb` (module rds). Alarming means it is at
   its ceiling or growing faster than it can: check which table grew (`pg_total_relation_size`) before raising it.
4. **Connections**: the budget is `(replicas + 1) x pool + 2` per service, checked in CI (ADR 0063). Over the alarm
   threshold, something outside the budget holds connections: `SELECT usename, application_name, count(*) FROM
   pg_stat_activity GROUP BY 1, 2` as the monitoring role. Raising a pool or a replica ceiling means raising the
   database's limit in `deploy/environments/<env>/connections.yaml` first.

## ElastiCache: `<node>-engine-cpu`, `-memory`

The rate limiter's buckets only (ADR 0055); its keys expire. Engine CPU means a request surge the limiter is doing its
job against: confirm on the gateway's `freightflow_gateway_rate_limited_total`. Memory near the limit with traffic
normal means keys not expiring: `INFO keyspace` through a port-forwarded `valkey-cli` as the gateway's user.

## Load balancer: `-alb-5xx`, `-gateway-no-healthy-target`, `-gateway-unhealthy-target`, `-gateway-p95-latency`

1. **No healthy target**: the API is down for everyone. `kubectl -n freightflow get pods -l app.kubernetes.io/name=api-gateway`
   and the gateway's readiness (`/actuator/health/readiness` on 8085). If the pods are ready, check the
   TargetGroupBinding: `kubectl -n freightflow describe targetgroupbinding api-gateway` and the controller's log.
2. **Unhealthy target**: one pod fails the health check; the others serve. Its logs and its readiness detail.
3. **ELB 5xx**: answered by the balancer, not the gateway (no target, a reset connection): usually a rollout that
   drained a pod too early. The deregistration delay (30 s) must outlast the pods' preStop sleep.
4. **p95 latency**: compare with the gateway's own latency SLO in Grafana; if only the balancer sees it, look at the
   targets' zones and the NAT gateway.

## WAF: `-waf-blocked`

A burst of blocked requests. The WAF log group (`aws-waf-logs-<name>`) names the rule: the IP reputation list or the
rate rules mean an attack being stopped, nothing to do; the common rule set blocking a real client's requests means a
false positive: set that rule to count in `infra/aws/modules/edge` through a reviewed change.

## NAT gateway: `-nat-port-allocation`

Outbound connections are being refused: the reference-rate fetches (banking), SES (notification), image pulls. Too
many concurrent connections to one destination: check which pods open them (the collector, a retry storm).

## Backups: the `<name>-backup-failed` event

A backup or copy job failed, aborted or expired (ADR 0056). AWS Backup's console names the job and the reason; run
the plan on demand once the cause is fixed, and confirm the next scheduled job and the copy to the second region
complete. The restore drill (docs/runbooks/restore.md) is the proof that the backups restore.
