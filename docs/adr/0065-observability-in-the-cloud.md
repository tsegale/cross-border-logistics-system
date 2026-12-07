# 65. Observability in the cloud: the in-cluster stack, and CloudWatch for what only AWS sees

Date: 2026-12-08 · Status: Accepted · Phase 8, section 4 · Keeps ADRs 0030 to 0033 (traces, metrics, logs, alerts)

## Context
On the laptop the services send traces and logs over OTLP to one collector, Prometheus scrapes their metrics, and
Grafana, Loki, Tempo and Alertmanager complete the stack; the SLOs, alerts and dashboards are code with promtool tests
(ADRs 0030 to 0033). Staging needs the same signals, the same alerts reaching a real channel, and what no pod can
measure: the managed database, cache, load balancer, WAF, NAT gateway and backups. The phase asks to decide between
running the Grafana stack in the cluster and Amazon Managed Service for Prometheus with Managed Grafana, on cost and on
keeping dashboards and alerts as code.

## Sources and measurements, checked 2026-12-08
- Measured on GitHub's ubuntu-24.04 runner (AMD EPYC 7763, 4 vCPUs), the full compose stack at one replica each, after
  the demo seed, the smoke test and one traced booking (`benchmarks/telemetry_volume.py`, CI): 19,461 active series;
  450.8 samples ingested per second, 1.17 billion in a 30-day month; Loki received 606 bytes a second (1.6 GB a
  month), Tempo 2,431 (6.3 GB a month, every trace kept). By job: services 7,177 series, gateway 3,663, collector and
  backends 4,154, remote write 3,175, Keycloak 1,255.
- AWS Price List API, eu-central-1 (publication 2026-10-14 for AMP, 2026-09-11 for AMG): AMP ingestion free to 40
  million samples a month, then 0.90 USD per 10 million to 2 billion; storage free to 10 GB-month, then 0.03 per
  GB-month; queries 0.10 per billion samples processed. Managed Grafana 9 USD per editor and 5 per viewer a month.
  CloudWatch Logs 0.63 per GB ingested, 0.0324 per GB-month stored; alarms 0.10 per alarm-metric a month, the first
  10 free. gp3 0.0952 per GB-month, m7g.large 0.0978 per hour (ADR 0053).
- Charts: kube-prometheus-stack 94.4.2 (Prometheus Operator v0.95.2); grafana-community's loki 21.6.5 (Loki 3.7.11)
  and tempo 3.2.1 (Tempo 3.1.1); grafana/helm-charts' tempo and grafana charts were deprecated on 2026-01-30, at
  Tempo 2.9.0 and Grafana 12.3.1, behind the laptop's versions.

## Decision
- **The Grafana stack in the cluster, not AMP and Managed Grafana.**
  - *Cost.* AMP prices metrics alone: at the measured 1.17 billion samples a month, (1.17 billion - 40 million) at
    0.90 per 10 million is 102 USD a month for one replica of each service; staging runs two of each, which doubles
    the services' and the gateway's 10,840 series and makes about 1.8 billion samples, 160 USD (a projection from the
    measured per-job counts, before kube-state-metrics and cAdvisor). Logs and traces would still need Loki and
    Tempo, or CloudWatch Logs at 0.63 per GB. In the cluster, Prometheus (2 GiB), Loki (512 MiB), Tempo (768 MiB),
    Grafana, Alertmanager, kube-state-metrics and the collectors request about 6 GiB, three quarters of an m7g.large's
    8 GiB, about 54 USD a month, plus 70 GB of gp3 for 15 days of metrics and 14 of logs and traces, 6.66 USD.
  - *As code.* The laptop's rule files, promtool tests and generated dashboards are used as they are: copied into the
    chart by `scripts/observability_assets.py`, with CI failing when the copies differ. AMP would need the rules
    converted to its rule-group namespaces and the dashboards pushed through Managed Grafana's API, a second form of
    the same thing to keep in step.
- **The OpenTelemetry Collector as an agent and a gateway** (`deploy/charts/freightflow-telemetry`), in the
  application's namespace: the services send OTLP to the agent on their own node (a Service with
  `internalTrafficPolicy: Local`, TLS verified by name); each agent sends every span of a trace to one gateway replica
  (the load-balancing exporter keyed by trace id), so tail sampling sees whole traces; the two gateways redact, sample
  (10 % of ordinary traces on staging, every error, slow and money-moving one kept) and export, and read Kafka's lag
  and the databases' statistics as their monitoring users, as on the laptop. Same image, same pipelines.
- **The same SLOs, alerts and dashboards.** ServiceMonitors scrape the services over mutual TLS as the `prometheus`
  identity they already allow, with the laptop's `job` and `service` labels. What the laptop's collector reads from
  Docker and certificate files comes from cAdvisor, kube-state-metrics and cert-manager through three recording rules
  (`kubernetes/adapters.yml`) under the laptop's names, with a promtool test in which ContainerMemoryNearLimit and
  CertificateNotRenewed fire, unchanged, from the cluster's series.
- **Alerts by email, as on the laptop, through Amazon SES**: Alertmanager's configuration is a Secret External Secrets
  writes from the SES SMTP login and the on-call address (`<prefix>/alerting`, filled by hand), never in git. The zone
  is an SES identity with Easy DKIM records (`infra/aws/modules/edge/email.tf`).
- **CloudWatch for what only AWS sees** (`infra/aws/modules/alarms`): per database CPU, freeable memory, free storage
  and connections (alarming at 180 of the 200 the connection budget allows, ADR 0063); per Valkey node engine CPU and
  memory; the load balancer's own 5xx, its target group's healthy and unhealthy hosts and the p95 target response
  time (possible now that OpenTofu owns the balancer, ADR 0057); WAF blocked requests; NAT port allocation errors; and
  any failed, aborted or expired backup or copy job (an EventBridge rule). All to one SNS topic, encrypted with the
  environment's key, mailed to the owner. 26 alarms on staging, 1.60 USD a month. `docs/runbooks/cloud-alarms.md`.

## Consequences
- The observability stack competes with the services for the workload nodes; its requests are in the node estimate.
- One Prometheus and one Loki on staging: a node replacement loses minutes of metrics and logs, not days. Production
  would run two Prometheus replicas and object storage for Loki and Tempo.
- node-exporter is not deployed: it needs the host, which the restricted profile forbids, and no rule reads node
  metrics. Node pressure shows as the pods' own memory and CPU, which cAdvisor reports.
- SES starts in the sandbox: alert mail reaches only verified recipients until AWS grants production access.
