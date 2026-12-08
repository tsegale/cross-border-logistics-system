# 66. Staging in time-boxed sessions: a standing root, an ordered teardown, a hard stop on spending

Date: 2026-12-08 · Status: Accepted · Phase 8, before section 5 · Changes ADRs 0050, 0056, 0057, 0060, 0064, 0065

## Context
Staging costs about 1,224 USD a month as built (docs/benchmarks/cloud-cost.md), most of it fixed: EKS, the nodes,
Multi-AZ RDS and the NAT gateway cost the same idle as busy. The owner's decision: no environment stays up. Staging runs
only in time-boxed sessions of full staging, built and torn down the same day, within 100 USD in total for section 5's
experiments. Rebuilding an environment every session exposes what the code assumed it would do only once:

- the zone's NS records at name.com, the certificate's validation, the SES identity's verification and the alerts
  topic's email confirmation are each a step by hand after a first apply;
- the secrets an outside party issues (SES's SMTP login, the carrier's DCSA key, the alert address) would be destroyed
  with the environment and have to be filled again;
- a locked backup vault cannot be deleted while it holds recovery points, nor its lock once the grace time is over
  (AWS Backup, Vault Lock), so staging's `tofu destroy` would leave the vaults, and the keys they depend on, in its
  state for good, and the recovery points are unreadable once the key that encrypts them is deleted;
- names that must be unique collide on the next build: an RDS final snapshot's fixed identifier, a Secrets Manager
  secret still in its recovery window, a log group RDS or EKS made outside OpenTofu;
- what Kubernetes controllers make is not in OpenTofu's state: Karpenter's instances and instance profile, the volumes
  a claim leaves under `reclaimPolicy: Retain`. Removed in the wrong order, they are left running or block the VPC's
  deletion;
- an apply on every merge to main would rebuild staging outside a session.

## Sources, checked 2026-12-08
- AWS Backup, Vault Lock: "Vaults locked in compliance mode cannot be deleted once the cooling-off period ("grace
  time") expires if any recovery points are in the vault"; "Backups within a locked vault cannot be deleted until their
  lifecycle completes." DeleteBackupVault: "A vault can be deleted only if it is empty."
- AWS Budgets: "AWS Budgets information is updated up to three times a day. Updates typically occur 8 to 12 hours after
  the previous update." The first two action-enabled budgets are free. An action may apply an IAM policy, through a
  service role trusted by `budgets.amazonaws.com` with `iam:AttachRolePolicy` and `iam:DetachRolePolicy`. A reversed
  action is no longer evaluated for the rest of the budgeted period; nothing read says the policy is detached on its own
  when a new period starts.
- ACM: certificates are renewed automatically while "in use (associated with other AWS resources) as long as the DNS
  validation record remains in place"; public certificates are valid for 198 days until 2027-03-15.
- Secrets Manager: a deleted secret waits 7 to 30 days unless deleted with ForceDeleteWithoutRecovery (OpenTofu's
  `recovery_window_in_days = 0`); "If you delete a DB instance that manages a secret in Secrets Manager, the secret and
  its associated metadata are also deleted" (RDS).
- KMS pricing: "There is no charge for customer managed KMS keys that you manage and are scheduled for deletion."

## Decision
- **A standing root, `infra/aws/standing`**, applied once by the owner and never destroyed while the account is in
  use: the zone with its CAA record, the certificate with its validation records, the SES identity with its DKIM
  records, the three secrets filled by hand, the alerts topic with its confirmed subscriptions, the environment's two
  KMS keys (alias `freightflow-staging`, `freightflow-staging-backup`), the two locked vaults, and the account's
  budget. Staging reads them as data sources, by name and alias, and changes none of them. Resources carry
  `environment=standing`. The NS records at name.com are set once.
- **Staging is rebuilt from nothing each session**: no final snapshot and no retained automated backups on delete
  (`keep_backups_on_delete = false`), generated secrets deleted without a recovery window, RDS's log groups made by
  OpenTofu before the instances so they go with them. Its `tofu destroy` must leave the state empty.
- **Teardown in order** (`scripts/staging_teardown.sh`): Argo CD stops syncing; the services' applications go first,
  while the AWS Load Balancer Controller still runs, and the script waits until the TargetGroupBinding is gone and the
  target group has no target; then the platform (Kafka) and observability applications; then the nodes, waiting until
  Karpenter's instances are gone; then `tofu destroy`; then the volumes the claims left and EKS's log group should it be
  recreated. The load balancer, its target group and its security groups are OpenTofu's (ADR 0057) and external-dns is
  not used, so nothing at the edge is made by a controller.
- **A leftover check** (`scripts/staging_leftovers.py`) lists, in eu-central-1 and eu-west-1, everything tagged
  `environment=staging` and every EC2 instance, volume, network interface, load balancer and log group, tagged or not,
  and fails on anything outside the table of expected leftovers in docs/deployment.md, step 8. It has a self-test with
  a case for each kind of stray.
- **Workflows**: `staging-up.yml` (manual, in the approved `staging` environment) brings staging up to a passing smoke
  test; `staging-teardown.yml` takes it down on demand and at 22:00 Windhoek time (20:00 UTC) when the leftover check
  says it is still up. Both time each phase (docs/benchmarks/cloud-up-down.md) and share one concurrency group with
  `infra.yml`'s apply, which now applies main only while staging is up.
- **The addresses are committed by the bring-up.** Every session's apply makes new ARNs (target group, RDS's master
  secrets, the VPC), and Argo CD reads them from `deploy/environments/staging/aws.yaml` on main. The bring-up, running
  in the approved environment, renders and checks them (`deploy/check-environment.sh`) and pushes that one file to main.
  This narrows ADR 0060's reviewed commit for addresses only; images are still promoted by a reviewed commit.
- **A hard stop on spending**: the budget covers the whole account (FreightFlow's alone), not a cost allocation tag,
  which would miss untagged spending and anything before the tag is activated. At 100 % actually spent, an AWS Budgets
  action attaches a deny-all policy to `freightflow-ci-apply`, automatically. The teardown runs as its own role,
  `freightflow-ci-teardown`, which is not stopped, so a session can still be taken down after the stop. Neither CI role
  may change the budget, its action, the stop policy or the role Budgets attaches it with, nor write the standing or
  bootstrap state. The owner lifts the stop by reversing the action in the Budgets console.

## Consequences
- **The stop is a backstop, not the first control.** Budgets sees actual cost up to three times a day, so it can act
  8 to 12 hours after the spending. The first controls are the nightly teardown and each session's plan
  (docs/chaos/cloud-sessions.md).
- **Backups only on demand during a session.** The backup plan's 01:00 and 03:00 schedules never fall inside a session,
  so each session starts the backups it needs (a continuous recovery point and a daily-rule copy) on demand. Recovery
  points stay in the locked vaults for 7 or 14 days after the session, and their storage is billed meanwhile.
- **The certificate is not renewed between sessions.** ACM renews it only while the load balancer uses it; the
  bring-up refuses one with less than 14 days left, and replacing it is one apply of the standing root.
- **What the standing root costs between sessions**: the zone (0.50 USD a month), two keys (1 each), three secrets
  (0.40 each) and the locked vaults' storage; the budget, its action and the topic are free at this use.
- **The teardown role has the apply role's rights.** It can be assumed only from the `staging-teardown` environment on
  main, so changing what it runs is a reviewed change to `staging-teardown.yml`; its trust and its exemption from the
  stop are recorded in docs/threat-model.md.
- **GitHub may start a scheduled run late under load, and disables schedules in a repository without activity for 60
  days.** The teardown at the end of a session is still run by hand; the schedule catches a forgotten one.
- The scaled-down configuration stays an option in docs/benchmarks/cloud-cost.md, priced and not applied.
