# The region lost

When: eu-central-1 (Frankfurt) is unavailable as a whole, or for long enough that standing the system up elsewhere is
faster than waiting, as AWS's Health Dashboard says. One zone lost is not this: the system rides that out in the other
two (Multi-AZ RDS and ElastiCache, three Kafka brokers with two in sync, pods spread over zones; section 5's
`zone-lost` experiment). Phase 8, section 5; ADRs 0051, 0056, 0066.

This runbook has been written and reviewed, not drilled: a full regional failover is optional in section 5 and not
planned (docs/chaos/cloud-sessions.md). Its recovery times are objectives until a drill measures them.

## What is where

| What | eu-central-1 (lost) | eu-west-1 (Ireland) | Elsewhere |
| --- | --- | --- | --- |
| The four databases' data | the instances, their automated backups and AWS Backup's continuous recovery points | **RDS's replicated automated backups** (snapshots and transaction logs, 7 days, point-in-time; `aws_db_instance_automated_backups_replication`, ADR 0051), encrypted with the standing root's eu-west-1 key | |
| Locked copies | the primary vault | **the copy vault `freightflow-staging-copy`** (compliance-mode lock, 7 to 35 days, ADR 0056): the snapshots a session copied there | the backup account's vault, if one was set up (deployment.md step 7) |
| Encryption keys | the environment's key | **the backup-region key** (infra/aws/standing), which decrypts both of the above | |
| Kafka's topics | Strimzi's volumes (EBS) | nothing | |
| Valkey | the rate limiter's counters | nothing (they rebuild in seconds) | |
| Secrets Manager | every secret: generated (database roles, the realm) and filled by hand (smtp, alerting, the carrier's key) | nothing: no secret has a replica | the owner's records for the three filled by hand |
| OpenTofu's state | the state bucket and its key (bootstrap) | nothing | |
| The certificate, the alerts topic, SES's identity | regional, all three | nothing | |
| DNS | | | Route 53 is global: the zone and its NS records at name.com survive |
| IAM (the OIDC provider, the CI roles, the budget's stop) | | | global, survives |
| Images | | | ghcr.io, signed (ADR 0061), survive |
| What runs where | | | git: Argo CD's applications, the charts, the environment's values |

Staging runs only in sessions (ADR 0066): outside one, a region loss costs nothing but the standing root's resources
in eu-central-1, and section "When staging is down" below applies.

## What the second region gives

- **RPO, the databases**: the replicated automated backups' latest restorable time. AWS describes the replication as
  asynchronous, with a lag of about 5 to 30 minutes ([AWS Prescriptive Guidance, DR for RDS](https://docs.aws.amazon.com/prescriptive-guidance/latest/dr-standard-edition-amazon-rds/dr-matrix.html),
  checked 2026-12-09). Not yet measured here. The locked copies are older (they are copied once a session), and are
  the fallback when the replicated backups are unusable.
- **RPO, the events**: every event still on Kafka's topics and not yet consumed is lost with the brokers. What a
  database had written to its outbox but not published is restored with it and published again. What a consumer
  applied is in its own database, at the database's RPO. A consumer's effect that falls between its database's
  restore point and the producer's is the gap scripts/after_restore.py lists (captures to collect by hand).
- **RTO, objective 4 hours**, the sum of: a new state backend and the standing pieces (about 30 minutes), the
  environment's apply in the new region (the bring-up, docs/benchmarks/cloud-up-down.md, measured per session in
  eu-central-1), the four restores in parallel, which depend on the data's size and the log to replay (not measured
  cross-region), and the repairs below. Until a drill measures it, 4 hours is a target, not a result.

## Decide

The owner decides, with AWS's Health Dashboard open: a region-wide event expected to last longer than the RTO.
Everything below assumes eu-central-1 cannot be reached at all; nothing in it is undone by Frankfurt coming back, and
the way back is a planned move later, not a second emergency.

## Steps

Commands run from the owner's machine, with the owner's credentials. `R=eu-west-1`, `B=eu-north-1` (Stockholm, the new
backup region, also in the EU).

1. **A new state backend in eu-west-1.** The bootstrap root takes `region`, and its bucket and key are per region
   (`freightflow-tfstate-<account>-<region>`). As on the first day (docs/deployment.md step 1): a local backend first,
   then the state moved into the bucket it makes. IAM is global and already exists, so it is imported before the apply:
   ```
   cd infra/aws/bootstrap
   cp bootstrap_override.tf.example bootstrap_override.tf && tofu init
   tofu import -var region=$R aws_iam_openid_connect_provider.github \
     arn:aws:iam::<account>:oidc-provider/token.actions.githubusercontent.com
   for role in plan apply teardown verify; do tofu import -var region=$R "aws_iam_role.$role" "freightflow-ci-$role"; done
   tofu plan -var region=$R      # anything else it would create that exists: import it too
   tofu apply -var region=$R
   rm bootstrap_override.tf
   printf 'bucket = "%s"\nregion = "%s"\n' "$(tofu output -state=bootstrap.tfstate -raw state_bucket)" $R > backend.hcl
   tofu init -migrate-state -backend-config=backend.hcl
   ```
2. **The standing pieces in eu-west-1**: a new state key (`standing/$R/terraform.tfstate`), `-var region=$R
   -var backup_region=$B`. Import what is global and kept: the zone (`aws_route53_zone.this`), the budget, its stop
   policy and role. It creates a new certificate (validated in the same zone), SES's identity in eu-west-1 (its DKIM
   records join the zone's), the alerts topic, the secrets, and new vaults and keys. Fill the three secrets from the
   owner's records (docs/deployment.md step 2); confirm the alerts subscription.
3. **What git names as Frankfurt**, one reviewed commit: the backend's `region` in `infra/aws/environments/staging/versions.tf`
   (or `-backend-config`), the load balancer controller's `region` (deploy/argocd/staging/apps), Karpenter's `zones`
   (deploy/charts/freightflow-nodes), the platform's `aws.region`, SES's host in notification-service's and the
   observability chart's values (`email-smtp.eu-west-1.amazonaws.com`). `aws.yaml` is rewritten by the bring-up.
4. **The environment in eu-west-1**: `REGION=$R scripts/staging_up.sh` from the owner's machine, with the new
   `backend.hcl` and `-var region=$R -var backup_region=$B` in `TF_CLI_ARGS_apply` (the "Staging up" workflow names
   eu-central-1 and would need the same change in step 3's commit). It applies a new VPC, EKS, empty RDS instances, Valkey and the edge,
   installs Argo CD and syncs everything. The services start on empty databases: **scale them to zero as soon as Argo
   CD has synced** (`kubectl -n freightflow scale deployment --all --replicas=0`) so no booking is accepted before the
   data is back, and turn the root's and the services' automated sync off (as scripts/cloud_ops.py does).
5. **The databases from the replicated backups**, all four at once, each to a new instance in the new VPC:
   ```
   aws rds describe-db-instance-automated-backups --region $R      # each database's DBInstanceAutomatedBackupsArn
   aws rds restore-db-instance-to-point-in-time --region $R --use-latest-restorable-time \
     --source-db-instance-automated-backups-arn <arn> --target-db-instance-identifier freightflow-staging-<db>-restored \
     --db-subnet-group-name freightflow-staging --vpc-security-group-ids <the postgres security group> \
     --db-parameter-group-name <the environment's postgres17 group> --multi-az --no-publicly-accessible \
     --ca-certificate-identifier rds-ca-rsa2048-g1 --manage-master-user-password
   ```
   Record each one's restored time: it is that database's RPO. The new master secret replaces the lost one; the
   database bootstrap sets every role's password from the new Secrets Manager values when it next runs against the
   restored instance (the services' own passwords in the lost region are gone with it).
6. **Point each workload at its restored instance**, through its Argo CD application, as the restore drill does
   (scripts/chaos_cloud.py `pitr-restore`): the Helm parameter `aws.postgres.<db>.host` on each service's application,
   on db-bootstrap's (with the restored instance's master secret) and on Keycloak's. Sync db-bootstrap first.
7. **Repair before traffic**, as docs/runbooks/restore.md does on the laptop, with the cluster's access
   (`FREIGHTFLOW_TARGET=remote FREIGHTFLOW_CLUSTER=1`): `scripts/after_restore.py banking --host <restored>`, then
   logistics and notification with `--restored-to` their restored times. The topics are new and empty, so sequences
   need no moving; lost holds are made again; the captures to collect are listed for the owner.
8. **Traffic**: scale the services up, run the smoke test and the auditor through the edge
   (`scripts/smoke_test.sh`, `scripts/audit_invariants.py` with `FREIGHTFLOW_TARGET=remote`). DNS needs no change:
   the edge's alias record is the environment's, made by its apply in the same zone.
9. **Afterwards**: the old region's resources are deleted when it is back (its own teardown, then the leftover check
   in eu-central-1); the locked vault in Frankfurt keeps its recovery points to their lifecycle's end, as designed.

## When staging is down

Between sessions there is nothing to fail over: the standing root's pieces in eu-central-1 are lost or unavailable,
and the next session starts with steps 1 to 3 above instead of docs/deployment.md's, then a normal bring-up in
eu-west-1.

## Not covered

- The control plane of a region other than the two: the backup account's vault (deployment.md step 7) is the copy that
  survives the loss of the account itself, a different event.
- A drill: when one is run, its timings replace the objectives above, and this runbook is corrected from what it got
  wrong.
