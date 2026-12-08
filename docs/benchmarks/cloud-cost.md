# Monthly cost on AWS

**Status: an estimate, not a measurement.** Staging has not been applied yet. It runs only in time-boxed sessions of
full staging, built and torn down the same day, within 100 USD in total for section 5 (ADR 0066). The measured figure
from Cost Explorer for the sessions goes in the last section, with the dates and the account named.

## Method

- Every unit price is from the AWS Price List API for eu-central-1 (Frankfurt), on-demand, Linux, queried on
  2026-12-07; a month is 730 hours. Prices are in USD, before tax.
- Quantities are what `infra/aws/environments/staging` creates with `infracost.tfvars` (as built) and
  `scaled-down.tfvars`, and usage as in `infra/aws/infracost-usage.yml`.
- Infracost was the intended tool. Its CLI 2.22.1 on Windows could not scan this repository: it rejected every local
  module path as "not within the repository", and with the modules flattened its parser hung. CI's Infracost job
  (the v0.10 image on Linux) produces the official breakdown on every infrastructure pull request once the
  `INFRACOST_API_KEY` secret is set; when it has run, its total goes beside this table.
- Karpenter chooses the workload instances, so those nodes are estimated from the pods' requests: staging requests
  5.5 vCPU and 11.9 GiB at minimum replicas, plus about 6 GiB for the observability stack (ADR 0065), which three
  m7g.xlarge (4 vCPU, 16 GiB each) hold with room for a rollout's surge.

## The estimate

| Item | Quantity (as built) | As built | Scaled down | Quantity (scaled down) |
| --- | --- | ---: | ---: | --- |
| EKS control plane | 1 cluster, standard support | 73.00 | 73.00 | the same |
| System nodes | 3 × m7g.large (0.0978/h) + 40 GB gp3 each | 225.61 | 95.52 | 3 × t4g.medium |
| Workload nodes (Karpenter) | 3 × m7g.xlarge (0.1955/h) + 40 GB gp3 each | 439.57 | 293.05 | 2 × m7g.xlarge, one replica of each service |
| Volumes (gp3) | Kafka 3 × 20 GB; Prometheus 30, Loki 20, Tempo 20 GB | 12.38 | 12.38 | the same |
| RDS PostgreSQL 17 | 4 × db.t4g.small Multi-AZ, 20 GB gp3 each | 238.00 | 29.75 | 1 × db.t4g.small Single-AZ, shared |
| ElastiCache for Valkey | 2 × cache.t4g.small | 42.05 | 21.02 | 2 × cache.t4g.micro |
| Regional NAT gateway | 3 zones (ADR 0052's worst case) + 30 GB processed | 115.44 | 115.44 | the same |
| Application Load Balancer | 1 LCU on average | 25.55 | 25.55 | the same |
| AWS WAF | 1 web ACL, 6 rules, 2 million requests | 12.20 | 12.20 | the same |
| Secrets Manager | 14 secrets (4 managed by RDS) | 5.60 | 4.40 | 11 secrets |
| KMS | 3 customer managed keys | 3.00 | 3.00 | the same |
| CloudWatch Logs | about 30 GB ingested (EKS audit, flow logs, WAF) | 19.87 | 19.87 | the same |
| CloudWatch alarms | 26 (10 free) | 1.60 | 0.40 | 14 |
| Route 53 | 1 hosted zone | 0.50 | 0.50 | the same |
| AWS Backup | copies to eu-west-1, about 80 GB, and vault storage | 10.00 | 4.00 | approximate in both |
| **Total, USD per month** | | **1,224.36** | **710.08** | |

## Staging in sessions

The table above is staging left up for a month. It is not run that way: each session builds full staging, runs its
experiments and tears it down the same day (docs/chaos/cloud-sessions.md).

- **An hour of full staging**: 1,224.36 / 730 = about 1.68 USD, the pro-rata of the table, assuming every line is
  charged for the hours it exists. The largest lines (EC2, EKS, RDS, ElastiCache, the NAT gateway, the ALB) are priced
  per hour in the price list; whether every smaller one is prorated the same way is what the first session's Cost
  Explorer figure checks.
- **A ten-hour session**, bring-up and teardown included: about 17 USD before backups and data transfer.
- **Between sessions, the standing root** (infra/aws/standing): the Route 53 zone 0.50 USD a month, two KMS keys 1.00
  each, three secrets 0.40 each: 3.70 USD a month, plus the locked vaults' storage while recovery points last (14 days
  at most). The budget, its action (the first two action-enabled budgets are free) and the SNS topic cost nothing at
  this use.
- **Section 5's allowance**: 100 USD. Two sessions of at most ten hours (about 34 USD), the standing root for the month
  and the backups leave room for a third session to rerun what failed. The account's budget is set to 100 USD, and at
  100 % actually spent AWS Budgets stops every further apply (ADR 0066); Budgets updates up to three times a day, so
  the nightly teardown at 22:00 Windhoek time is the first control.

## What it leaves out, and what moves it

- **Backups are approximate.** RDS bills its backup storage beyond 100 % of the provisioned storage at its own rate,
  which was not queried; the AWS Backup line is a round figure.
- **Data transfer** between zones (Kafka's replication, the services' calls across zones) and to the internet is not
  estimated; at staging's traffic it is cents. It is the first line to check in Cost Explorer.
- **The scaled-down column is an option, priced and not applied.** It puts the four databases on one instance, which
  the charts and `scripts/aws_values.py` do not support (they expect a host per database, ADR 0051). Sessions of full
  staging were chosen instead: the experiments run against the architecture as designed, and the hours, not the
  shape, are what is cut.
- **Most of the cost is fixed**: EKS, the nodes, Multi-AZ RDS and the NAT gateway cost the same whether staging is
  used or idle, which is why it is never left up. What a teardown leaves behind, and for how long, is listed in
  docs/deployment.md, step 8.
- **The budget** (infra/aws/standing) covers the whole account and mails the owner at 50, 80 and 100 % of
  `monthly_budget_usd`, and on a forecast past 100 %.

## Measured

Not yet: staging has not run. After each session, Cost Explorer's figure for its day goes here (by service, so the
hourly estimate above can be checked line by line), with the NAT gateway's hours per zone (the one price whose billing
unit ADR 0052 could not settle from the documentation).
