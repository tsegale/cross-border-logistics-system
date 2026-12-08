# 56. Backups in locked vaults, in a second region

Date: 2026-12-03 · Status: Accepted · Phase 8, section 1 · Builds on ADRs 0046 (point-in-time recovery), 0051 (RDS)

## Context
Phase 7 deferred off-site, object-locked backups. On AWS the threat is the account itself: someone holding an
administrator's credentials can delete RDS instances, their automated backups, snapshots and any ordinary vault, in
every region. The backups have to survive that, and a region's loss.

## Sources, checked 2026-12-03
- AWS Backup Developer Guide, Vault Lock: in compliance mode, "Once the grace time expires, the vault and its lock are
  immutable and cannot be changed or deleted by any user or by AWS"; deleting a recovery point or shortening its
  lifecycle is denied, the root user included; grace time at least 3 days; minimum retention at least 1 day. After an
  account is closed and its 90-day suspension ends, AWS deletes the vault's contents even under Vault Lock.
- AWS Backup, point-in-time recovery: continuous backups for RDS DB instances (not Multi-AZ DB clusters), up to 35
  days; continuous backups cannot be copied ("does not allow copying transaction logs"), so cross-region copies are
  snapshots.
- AWS Backup, logically air-gapped vaults: always compliance-locked and shareable to other accounts, but
  "Cross-Region copy to or from a logically air-gapped vault is not currently available" for RDS DB instances.
- RDS User Guide: automated backups can also be replicated to another region for point-in-time restore there
  (ADR 0051), but those replicas are not in a locked vault.

## Decision
Three layers, each answering a different loss:

| Copy | Where | Answers | Locked |
| --- | --- | --- | --- |
| RDS automated backups, 7 days (35 in production) | eu-central-1 | a bad migration or a deleted row: restore to the second | no |
| Their replication | eu-west-1 | the region lost: point-in-time restore there (ADR 0051) | no |
| AWS Backup continuous backups | vault `*-primary`, eu-central-1 | the account compromised: RDS's own backups deleted | compliance mode |
| AWS Backup daily snapshot copies | vault `*-copy`, eu-west-1 | the account compromised and the region lost | compliance mode |
| The same copies, optional | a vault in a separate backup account | the account closed | compliance mode, in that account |

- **Compliance mode, 3 days' grace.** The lock is applied by OpenTofu; it can be undone for three days (in case it
  was misconfigured) and is permanent after. Nobody, the root user included, can delete a recovery point in a locked
  vault before its lifecycle ends (7 days for the continuous backups, 14 for the snapshot copies in staging), nor
  shorten that lifecycle. Minimum retention 7 days and maximum 35 (staging): a job retaining less or more fails, so a
  recovery point can be neither short-lived nor kept, and billed, forever.
- **Why not a logically air-gapped vault**: it would be the better second layer (its storage is in an AWS-owned
  account), but it does not take cross-region copies of RDS, and the region is the other half of the threat.
- **The account's own closure** is the one thing these vaults do not survive: 90 days after closure AWS deletes
  them, lock or not. Only a copy in a second account survives that, so the plan copies there too when the account
  exists (`backup_account_vault_arn`). AWS Backup copies into another account only with cross-account backup turned
  on by the organization's management account, a vault access policy there allowing `backup:CopyIntoBackupVault`, and
  the source's customer managed key shared with that account; the last is code (the key's
  `BackupAccountCopiesRecoveryPoints` statement, present only when the vault's ARN is set), the first two are manual
  steps in docs/deployment.md, because it is the owner's account to create.

## Consequences
- **The vaults and the keys outlive the environment** (ADR 0066): a locked vault holding recovery points cannot be
  deleted, nor its lock after the grace time, and a recovery point is unreadable once its key is deleted. So the vaults
  and both keys are made by `infra/aws/standing`, which is never destroyed while the account is in use; staging's
  backup plan writes into them by name, and its teardown leaves only recovery points, until their lifecycles end (14
  days at most). Their storage is billed meanwhile (docs/benchmarks/cloud-cost.md).
- The RDS restore drill (section 1) restores from the vault as well as from RDS's own backups, so both paths are
  measured, and ends with the invariant auditor.
- KMS keys in both regions must outlive the recovery points they encrypt: their deletion window is 30 days and
  they are never scheduled for deletion while a vault holds anything.
