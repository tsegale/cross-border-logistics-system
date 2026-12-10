# Phase 8 report: cloud deployment

**Status: done, cloud sessions pending.** Everything Phase 8 builds is in git, validated and scanned in CI, and the
charts run on kind on every pull request. Nothing has been applied to AWS: the owner deferred section 5's sessions to
one week shortly before applying for roles, so every number that needs staging is pending below, and says so.

Dated 2026-12-10. Each number names where it was measured; an estimate is called an estimate.

## What was built

| Section | What | Where |
| --- | --- | --- |
| 0. The Phase 7 review | Migrations apart from the services, as a non-superuser owner, a Job on Kubernetes (ADR 0048); a restored database healthy only once its new timeline is archived and backed up; notification-service's memory explained; the knee three times with a profile; Dependabot (#14 merged, #15 applied to main as 94fa76d, #13 superseded) | `infra/postgres`, `scripts/check_hardening.py`, docs/benchmarks/knee.md, soak.md, restore.md |
| 1. Infrastructure as code | OpenTofu 1.13 for staging in eu-central-1 over three zones: VPC with a regional NAT gateway, EKS 1.37 with Karpenter on Graviton and Pod Identity, a Multi-AZ RDS instance per database, Strimzi Kafka, ElastiCache for Valkey, two Keycloak instances, Secrets Manager with External Secrets, the edge (Route 53, ACM, ALB, WAF), cert-manager, AWS Backup in compliance-locked vaults in two regions, alarms, a budget with a hard stop | `infra/aws`, ADRs 0050 to 0059, 0066 |
| 2. Kubernetes and GitOps | Helm charts for every workload (restricted Pod Security, read-only root, default-deny network policies, PDBs, zone spread), Argo CD in sync waves with promotion by digest, Kyverno admitting only CI-signed images, HPA and KEDA, migrations expand then contract | `deploy/`, ADRs 0060 to 0063 |
| 3. CI/CD to AWS | OIDC roles (plan on pull requests, apply from main behind an approval, verify after a deploy, teardown), fmt, validate, tflint and Trivy on every infrastructure pull request; a check that no generated secret is kept in the state. The plan and Infracost jobs are written and skip until the AWS account and `INFRACOST_API_KEY` exist: no plan has run in CI | `.github/workflows/infra.yml`, `staging.yml`, ADR 0064 |
| 4. Observability | The laptop's rules, promtool tests and dashboards in the cluster (OpenTelemetry agent and gateway, Prometheus, Loki, Tempo), CloudWatch alarms for what only AWS sees | ADR 0065, docs/runbooks/cloud-alarms.md |
| 5. Failure in the cloud | Staging in same-day sessions with a standing root, an ordered teardown and a leftover check (ADR 0066); the cloud experiments, the in-cluster knee and the session runner, each with a dry run, the pod and node faults tested on kind (ADR 0067); the region-loss runbook | `scripts/chaos.py --target`, `chaos_cloud.py`, `cloud_knee.py`, `cloud_session.py`, docs/chaos/cloud-sessions.md, docs/runbooks/region-loss.md |
| 6. Docs | ADRs 0047 to 0067, docs/deployment.md from an empty account and back (with the checklist for the week of the sessions), the threat model's cloud boundary, the cost, the README's Phase 8 section and its architecture diagram | docs/ |

## What was measured

| What | Result | Where measured |
| --- | --- | --- |
| The knee, three runs on one model (section 0) | 96 bookings a second in all three; payment at 128/s 88.1 to 98.1 a second (median 89.7); the runner's CPU is the ceiling, bookings and payments share logistics' 32 connections | GitHub-hosted runners, AMD EPYC 9V74, 4 vCPUs, run 46968948937 (docs/benchmarks/knee.md) |
| notification-service's memory (section 0) | Live data does not grow over a 2-hour soak; the committed heap grows toward its maximum | Intel Xeon 6975P-C, 4 vCPUs, run 46926267431 (docs/benchmarks/soak.md) |
| A restore cannot take traffic early (section 0) | Point-in-time RTO 38.5 s; a crash right after the restore brought back none of the 10 rolled-back holds | Intel Xeon 6975P-C, run 46898560111 (docs/benchmarks/restore.md) |
| The charts on kind | Installed with every image by digest; the smoke test passes (106 calls); three services rolled in turn under 4 bookings a second for 4 minutes: 961 accepted, none failed, outboxes drained, audit clean; admission refuses a tag or another workflow's signature; KEDA reads every lag | ubuntu-24.04 hosted runner, "Charts on kind" job, run 47971528611 |
| Section 5's faults on kind | See "Section 5's tooling on kind" below | ubuntu-24.04 hosted runner, "Section 5's experiments on kind" job, run 48548972786 |

**Cost: an estimate, not a measurement.** From AWS's price list for eu-central-1 (queried 2026-12-07): 1,224.36 USD a
month as built if left up, about 1.68 USD an hour; 710.08 USD scaled down, recorded as an option only; the standing
root about 3.70 USD a month (docs/benchmarks/cloud-cost.md). Section 5 is planned at under 50 USD of a 100 USD cap.
Cost Explorer's figures go in that file after each session.

### Section 5's tooling on kind

Run 48548972786, a GitHub-hosted ubuntu-24.04 runner, one run of each. The steady state is one booking a second through
a port-forward; the two rollouts add 4 a second from inside the cluster. Every accepted booking settled and every audit
passed.

| Experiment | Bookings accepted in the fault | Load inside the cluster | Also measured |
| --- | --- | --- | --- |
| A Keycloak pod killed | 26 of 26 | | 11 tokens issued, none refused; the pod replaced in 26 s |
| A Kafka broker killed, then its node drained and held 120 s | 546 of 547 | | No event found waiting a second or more in logistics' outbox, sampled every 5 s |
| Three services rolled in turn | 353 of 353 | 1,442 accepted, none failed | logistics 59 s, banking 80 s, notification 17 s |
| A node drained while logistics rolled | 343 of 343 | 1,442 accepted, none failed | The node drained in 30 s; p95 from outside 1.26 s, against 0.08 s before the fault; at most 46 bookings awaiting payment |
| notification's consumer paused, then resumed | 245 of 245 | | 690 events waiting, gone in 88 s; one replica to two, kind's most |

The one failed booking never reached the cluster: the port-forward lost its gateway pod to the drain at 13:08:01 and was
back a second later, and the booking failed to connect at that moment. The knee's Job at 4 bookings a second for 30 s:
120 accepted, none failed, p95 73.8 ms. That shows the Job works; it is not a knee.

**The drain failed bookings in three of the four runs before this one.** Inside the cluster:

| Run | Failed | Cause | Since |
| --- | --- | --- | --- |
| 48511145566 | 12 of 1,441 (11 as 503, one as 500) | kind's logistics database stopped, most likely out of memory; its state was not kept | Twice the memory; a stand-in that restarts fails the test |
| 48520647863 | None of 1,441 | | |
| 48529619803 | 92 of 1,441, all 503, over about 20 s | Most likely the drain evicting kind's only Redis; no logs were kept | Drains leave the stand-ins alone; a booking failed inside the cluster fails the test |
| 48539623383 | 1 of 1,442 (500) | The gateway's connection to a stopping pod, below; inferred, no logs were kept | Fixed in the gateway and the charts; the services' warnings are kept |

Staging has RDS and a replicated Valkey where kind has one pod of each. One clean run since the last fix does not prove
that a failure as rare as 1 in 1,442 is gone; the test runs on every pull request and fails if one comes back.

Running the faults on kind found four defects that staging would have had as well, three in the charts and one in the
gateway:

- **Every event topic had one replica.** The charts never set `KAFKA_REPLICATION_FACTOR`, so the services declared
  their topics with the laptop's default of 1 on a cluster of three brokers. With one broker drained, events waited up
  to 155 s in logistics' outbox (run 48511145566) and went out when its node came back; a lost disk would have lost
  them. The charts now set 3, with two in sync to write, and the experiment refuses to start on fewer.
- **No node could be drained.** Each service's PodDisruptionBudget also matched its migrate Job's pods. A Job has no
  scale subresource, so the budget could not count its expected pods and allowed no eviction. It now leaves them out.
- **A drain during a rollout deadlocked it.** The zone spread counted the old ReplicaSet's pods, and the cordoned node
  as an empty zone, so no node would take the new pod. Each ReplicaSet now spreads on its own and cordoned nodes do
  not count (`matchLabelKeys`, `nodeTaintsPolicy: Honor`).
- **The gateway could send a booking to a pod that was closing.** Its pool limited how long a connection sat idle, not
  how long it lived, so a busy one outlasted the pod's shutdown delay. A connection now lives at most 15 s and a
  stopping service pod serves for 25 s. A close without an answer is a 502 that asks for a resend with the same
  `Idempotency-Key`, no longer a 500 (ADR 0049). The knee has not been measured again with it.

And five in the tooling, which would have cost paid time in a session: a dry run that deleted `secrets/keycloak.env`;
load that outlived its 5-minute tokens; an auditor that gave up when the broker it had picked was gone; two Kafka tools
at once killed in a broker's container; and a drain that evicted its own load generator. Three more were in the kind
test alone: it passed although a fault had failed, its port-forward did not come back once its gateway pod was evicted,
and it passed although bookings had failed inside the cluster.

## The done-when, criterion by criterion

| Criterion | State |
| --- | --- |
| No running service can reach an owner or superuser credential; a restored database takes no traffic until its new timeline is safe | **Met** (section 0; `check_hardening.py` in CI; restore drill above) |
| From an empty account the documented steps bring FreightFlow up over HTTPS on the subdomain and tear it down leaving nothing billable | **Written and automated, not run**: docs/deployment.md, `staging_up.sh`, `staging_teardown.sh`, the leftover check (its self-test passes in CI). Pending the sessions |
| The smoke test and the invariant auditor pass against staging; a rollout under load fails no request | **On kind: met** (run 47971528611). On staging: pending session 1, step 0 and step 3 |
| A zone lost, an RDS failover, a Keycloak pod or the Redis primary lost each end with the auditor passing and refused bookings measured; Keycloak's loss refuses none | **Tooling ready**; the Keycloak pod's loss runs on kind in CI. On staging: pending, session 1 steps 4, 5, 8 and session 2 step 3 |
| Backups cross-region and locked; an RDS point-in-time restore measured | **Built** (ADR 0056, the standing root's vaults). The restore's measurement is pending, session 2 step 2 |
| The charts pass on kind on every pull request; the laptop stack starts cold with one command | **Met** (CI's "Charts on kind" and compose jobs) |
| The monthly cost measured; a budget alarm set | **Estimated, not measured**; the budget, its alarms and its stop are code in the standing root, applied with it. Pending the sessions |

## Skipped or deferred, and why

- **The sessions on staging (section 5's results, the bring-up and teardown times, the cost measured).** The owner's
  decision: no environment stays up, and the sessions run in one week shortly before applying, within 100 USD. The
  code for them is built and tested on kind so that week needs no new code.
- **A shared database for the scaled-down variant.** Not made, by the owner's decision; its figure is recorded in
  docs/benchmarks/cloud-cost.md as an option.
- **A full regional failover drill.** Optional in the phase's brief and not planned: the runbook says what is in
  eu-west-1, the RPO AWS gives for replicated backups (5 to 30 minutes, not measured here), an RTO objective of
  4 hours, and the steps, including what must change in git.
- **AWS Fault Injection Service.** Its actions are billed per action-minute; the zone's loss is scripted instead
  (cordon, a deny-all network ACL, the failovers), at no extra cost.
- **AWS Backup's continuous backup in a session.** AWS takes none on demand, and the plan's first runs after the
  session; the restore drill uses RDS's own automated backups, and the session takes on-demand snapshots and copies.
- **Production.** Laid out beside staging, not applied.
- **Infracost on Windows.** Its CLI 2.22.1 could not scan the repository there; CI's job on Linux gives the breakdown
  once the owner sets `INFRACOST_API_KEY`.
- **The migrate Job's pod behind the service's address.** The Job's pod carries the labels the Service selects, so for
  the seconds it runs it can be listed as an endpoint although it serves nothing. Found by reading the chart, not seen
  in a test: the rollouts tested restart the Deployments and do not run the Job. The fix is a label only the server's
  pods have, added to the pods in one release and to the Service's selector in the next (expand, then contract), since
  doing both at once would leave the old pods out of the Service during the rollout.
- **external-dns.** Removed in PR #33: the load balancer and its record are OpenTofu's, so no controller makes DNS.

## Before the first session

docs/deployment.md, "The week of the sessions": the paid plan, advanced features, a budget and Cost Anomaly Detection
first; then steps 1 and 2; then `scripts/cloud_session.py session-1` and `session-2`.
