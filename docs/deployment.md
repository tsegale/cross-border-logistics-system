# Deploying FreightFlow to AWS

Staging in eu-central-1 (Frankfurt), three zones, from an empty AWS account to a running system and back to
nothing. What is built and why: ADRs 0050 to 0066; what it costs: docs/benchmarks/cloud-cost.md. Production is laid
out beside staging and not applied.

**Staging runs only in time-boxed sessions** (ADR 0066): built and torn down the same day, never left up. What a
session needs and must not lose (the zone, the certificate, the keys, the locked vaults, the secrets filled by hand,
the alerts topic, the budget) is a standing root applied once. A session is then two workflow runs: `Staging up` and
`Staging teardown`, which also runs every evening at 22:00 Windhoek time if staging is still up.

Steps 1 and 2 are run once by the owner with their own short-lived credentials (IAM Identity Center). No credential,
password or key is ever typed into a file in this repository, a shell history or a chat.

## The week of the sessions: a checklist

Section 5 runs both sessions in one week (docs/chaos/cloud-sessions.md). Nothing in AWS exists before that week, and
everything is done in this order, each line ticked before the next:

- [ ] **Upgrade the account to the paid plan** (AWS Settings, "Upgrade plan"). A new account starts on the free plan,
      which leaves out some services and cannot join an organization ([choosing a plan](https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/free-tier-plans.html),
      [upgrading](https://docs.aws.amazon.com/accounts/latest/reference/upgrade-account.html), checked 2026-12-09).
      Remaining credits carry over to the bills.
- [ ] **Turn on advanced features** (AWS Settings, Projects, "Explore advanced features"). It makes the account the
      management account of an AWS Organization, which IAM Identity Center's organization instance needs; it cannot be
      undone, and needs the paid plan first ([activate advanced features](https://docs.aws.amazon.com/accounts/latest/reference/activate-advanced-features.html),
      checked 2026-12-09).
- [ ] **A budget, by hand, before anything else**: Billing and Cost Management, Budgets, a monthly cost budget of
      100 USD with email alerts at 50, 80 and 100 % of actual cost and 100 % of forecast. It guards the days before the
      standing root's budget and its spending stop exist (step 2), which come later in this list.
- [ ] **Cost Anomaly Detection**: a monitor of AWS services and an alert subscription by email, immediate or daily.
      It flags a cost pattern the budget's thresholds would only see once spent.
- [ ] "Before anything: the account, by hand" below (Identity Center, billing access, the domain, the addresses).
- [ ] **Step 1**: state and CI roles, then the GitHub variables and environments.
- [ ] **Step 2**: the standing root (billable, about 3.70 USD a month), the NS records at name.com, the three secrets,
      the alerts subscription confirmed.
- [ ] `python scripts/cloud_session.py session-1 --dry-run` and `session-2 --dry-run` on main, then **session 1**
      (`python scripts/cloud_session.py session-1`), its leftover check passed.
- [ ] **Session 2**, with `--rerun` for anything that failed in session 1; its leftover check passed.
- [ ] The day after each: Cost Explorer's figure for the day in docs/benchmarks/cloud-cost.md; the session's results
      into docs/chaos/ and docs/benchmarks/cloud-up-down.md.

## Before anything: the account, by hand

Only the owner can do these; none of them costs anything.

1. **The account.** Create it with an address only you read. Give the root user a strong password and MFA (a passkey
   or a hardware key), create no access keys for it, and keep it for the few tasks only root may do.
2. **AWS Organizations**: the checklist's "advanced features" makes this account the management account of one.
   IAM Identity Center's organization instance needs it, and so does the optional backup account (step 7).
3. **IAM Identity Center** in eu-central-1: a user for yourself with MFA required, a permission set with
   `AdministratorAccess` and a session of at most 4 hours, assigned to this account. Then on your machine
   `aws configure sso` and `aws sso login`; every command below runs with that profile.
4. **Billing access** (Account, "IAM user and role access to Billing information": on), so your Identity Center role
   can read Cost Explorer and the budget. Open Cost Explorer once; it is off until then.
5. **The domain.** `staging.freightflow.mrparata.codes` is delegated from name.com (ADR 0057); you need access to
   `mrparata.codes`'s DNS there for step 2, once.
6. **The addresses that get mail**: the budget's and the alarms'. They go in the gitignored `terraform.tfvars` of the
   standing root, never in git.

## 0. Before anything is billed

Every apply of a billable root is preceded by its cost: `infracost breakdown` over
`infra/aws/environments/<env>` with `infracost.tfvars` (the full environment) and `scaled-down.tfvars`, using
`infra/aws/infracost-usage.yml`. Infracost's CLI 2.22.1 cannot scan this repository on Windows; run it on Linux or
macOS, or read the CI job's comment on the pull request. The estimate from AWS's price list, and what a session costs,
are in docs/benchmarks/cloud-cost.md.

Tools: OpenTofu 1.13.11, the AWS CLI v2, kubectl, Helm 4.3.2, Python 3.

## 1. State and CI roles (once per account)

The bootstrap creates the bucket every state lives in, its own included, so its first apply has nowhere to put its
state but a local file. A gitignored override switches it to a local backend for that apply; then the state moves
into the bucket, under `bootstrap/terraform.tfstate`, and the local file is deleted.

```sh
cd infra/aws/bootstrap
cp bootstrap_override.tf.example bootstrap_override.tf   # a local backend, for this first apply only
tofu init && tofu apply                                  # state in bootstrap.tfstate (gitignored)
tofu output        # state_bucket, state_key_arn, plan_role_arn, apply_role_arn, verify_role_arn, teardown_role_arn

# Into the bucket it just made: the override goes, the S3 backend in main.tf takes over.
rm bootstrap_override.tf
printf 'bucket = "%s"\nregion = "eu-central-1"\n' "$(tofu output -state=bootstrap.tfstate -raw state_bucket)" > backend.hcl
tofu init -migrate-state -backend-config=backend.hcl     # answer yes: copy bootstrap.tfstate to S3
tofu plan                                                # "No changes": the state in S3 is the same one
rm bootstrap.tfstate bootstrap.tfstate.backup
```

From then on the bootstrap is planned and applied by the owner with `tofu init -backend-config=backend.hcl`, its state
locked by a lock file in the bucket. Its state holds no secret, so it has the bucket's encryption with the state key
and no OpenTofu encryption block, whose key this root creates.

Copy `backend.hcl` (gitignored) to `infra/aws/standing/` and `infra/aws/environments/staging/`: the same bucket,
another key each.

Then GitHub (Settings of the repository), which turns on the AWS jobs of the workflows (ADRs 0064, 0066); until then
they skip and say so:

| Where | Name | Value |
| --- | --- | --- |
| Variable | `AWS_PLAN_ROLE_ARN`, `AWS_APPLY_ROLE_ARN`, `AWS_VERIFY_ROLE_ARN`, `AWS_TEARDOWN_ROLE_ARN` | the bootstrap's outputs |
| Variable | `TF_STATE_BUCKET` | `state_bucket` |
| Variable | `TF_VAR_OWNER` | as in `terraform.tfvars` |
| Variable | `TF_VAR_CLUSTER_ADMIN_ARNS` | the list as JSON: the apply role, the teardown role and your SSO role, e.g. `["arn:...:role/freightflow-ci-apply", "arn:...:role/freightflow-ci-teardown", "arn:...:role/<your SSO role>"]` |
| Variable | `TF_VAR_BACKUP_ACCOUNT_VAULT_ARN` | optional: the backup account's vault (step 7); unset or empty means none |
| Secret | `INFRACOST_API_KEY` | Infracost Cloud, Org settings, API key (CLI 2's `auth login` gives none); the cost difference on pull requests |
| Environment | `staging` | required reviewer: you; deployment branches: `main` only. The bring-up and `infra.yml`'s apply |
| Environment | `staging-verify` | deployment branches: `main` only; no reviewer (it reads the demo logins, changes nothing) |
| Environment | `staging-teardown` | deployment branches: `main` only; no reviewer, so the 22:00 schedule runs unattended |

## 2. What outlives every session: the standing root (once)

```sh
cd infra/aws/standing
cp terraform.tfvars.example terraform.tfvars      # gitignored: owner, monthly budget (100 for section 5), addresses
tofu init -backend-config=backend.hcl
tofu plan -out=standing.tfplan && tofu apply standing.tfplan
```

The first apply stops at the certificate's validation until the zone is delegated: add the four `name_servers`
outputs as NS records for `staging.freightflow` at name.com, then apply again. That is the only time they are set.

Then, once:

- **The three secrets only you can fill** (`tofu output secrets_to_fill`); everything else is generated each session
  (ADR 0060). Put each from a file only you can read, then delete the file:
  - `freightflow/staging/smtp`: `{"username": "...", "password": "..."}`, Amazon SES SMTP credentials (SES console,
    SMTP settings). The zone is an SES identity with its DKIM records; in the SES sandbox mail goes only to verified
    addresses, so verify your on-call address there, or request production access.
  - `freightflow/staging/alerting`: `{"to": "..."}`, where Alertmanager mails alerts (ADR 0065).
  - `freightflow/staging/dcsa/carrier-kalahari-freight`: `{"secret": "..."}`, the Notification-Signature key agreed
    with the carrier (ADR 0037).

  ```sh
  aws secretsmanager put-secret-value --secret-id freightflow/staging/smtp --secret-string file://smtp.json
  ```
- **The alerts topic's subscriptions**: each address receives a confirmation mail; click its link, or the alarms
  (ADR 0065, docs/runbooks/cloud-alarms.md) reach nobody.
- **The budget's stop** is live from now on: at 100 % of `monthly_budget_usd` actually spent, AWS Budgets denies
  everything to the apply role (ADR 0066). Budgets updates up to three times a day, so it can act hours late.

The certificate is valid for 198 days and ACM renews it only while a session's load balancer uses it. The bring-up
refuses one with less than 14 days left; then `tofu apply -replace=aws_acm_certificate.this` here issues a new one.

## 3. A session: staging up

Run the **Staging up** workflow (Actions, Staging up, Run workflow, on main) and approve it in the `staging`
environment. It runs `scripts/staging_up.sh`, which times each phase:

1. Preflight: the standing root is in place, the certificate has 14 days left, the three secrets have values.
2. `tofu apply` of `infra/aws/environments/staging`.
3. The environment's addresses: `scripts/aws_values.py` writes `deploy/environments/staging/aws.yaml`, which
   `deploy/check-environment.sh` renders, and the job pushes it to main when it changed (addresses and ARNs only,
   ADR 0066).
4. Argo CD installed with Helm, then the project and staging's root applied. Argo CD syncs in waves (ADR 0060): itself,
   the operators, the platform and the secrets, each database's owner role, Keycloak, and the services, each after its
   migrate Job.
5. Every Application synced and healthy.
6. The smoke test and the invariant audit through `https://api.staging.freightflow.mrparata.codes`.

The run's summary has the timings (docs/benchmarks/cloud-up-down.md); its artifact has the logs.

From your own machine instead: `TF_VAR_owner=... TF_VAR_cluster_admin_arns='[...]' scripts/staging_up.sh` with your
SSO profile and `backend.hcl` in place; it stops if `aws.yaml` changed, for you to commit and push, and continues when
run again.

First session, check once: every `*-db-bootstrap` Job completed. If one fails on `GRANT pg_monitor`, RDS's master user
lacks ADMIN on `pg_monitor` (ADR 0060's open point); record what RDS gives and adjust the bootstrap.

Watch Argo CD with `kubectl -n argocd port-forward svc/argo-cd-argocd-server 8443:443`; the initial admin password is
in the `argocd-initial-admin-secret` Secret: read it with kubectl, do not copy it anywhere.

## 4. During a session

- **A deploy** is a commit: the new image index's digest (CI's `image-<service>` artifact on main) in
  `deploy/environments/staging/<service>.yaml`. Argo CD applies it; reverting the commit rolls it back. The Staging
  workflow then runs the smoke test and the audit.
- **An infrastructure change** merged to main is applied by `infra.yml` only while staging is up; merged while it is
  down, the next session's bring-up applies it.
- **Backups**: the plan's schedules (01:00 and 03:00 UTC) do not fall in a session. Start what a session needs on
  demand (docs/chaos/cloud-sessions.md).

## 5. Section 5's sessions

The order of experiments, the time and money each session may take, and what each produces:
docs/chaos/cloud-sessions.md. `scripts/cloud_session.py session-1` (then `session-2`) runs a whole session from the
owner's machine on a clean main: the bring-up and teardown workflows (approved in GitHub), the backups, every experiment
and the knee, with results in `session-out/<session>/` (gitignored). It needs gh, aws, kubectl and git, and the
owner's credentials with an access entry on the cluster (`TF_VAR_CLUSTER_ADMIN_ARNS`). What it starts outside OpenTofu
(the restore drill's instance, a zone experiment's network ACL, its console and load-generator pods) the teardown
removes before `tofu destroy` (step 8).

## 6. The spending stop

When the budget's action has fired, every call of the apply role is denied: `Staging up` and `infra.yml`'s apply fail
at their first AWS call. The teardown still runs (its own role). To lift the stop, after deciding to spend more: AWS
Budgets, the `freightflow-account` budget, Actions, reverse the action (or raise `monthly_budget_usd` in the standing
root and apply it, then reverse). Nothing in CI can lift it.

## 7. Optional: a backup account (ADR 0056)

The only copy that survives this account being closed is one in another account. Without one, skip this step.

1. In Organizations, create a member account for backups only; reach it through Identity Center like this one.
2. In the management account, AWS Backup, Settings: turn on **cross-account backup**. Only the management account can.
3. In the backup account, in eu-central-1: a customer managed KMS key, and a backup vault encrypted with it, locked in
   compliance mode (the same 7 and 35 days as `modules/backup-vaults`). Give the vault an access policy that allows
   `backup:CopyIntoBackupVault` to this account (`arn:aws:iam::<this account>:root`), and nothing else.
4. Here, set `backup_account_vault_arn` to that vault's ARN in the standing root's `terraform.tfvars` and apply it (the
   environment's key then lets the backup account use it, `BackupAccountCopiesRecoveryPoints`, which AWS Backup
   requires for a copy encrypted with a customer managed key). Set the same ARN as the GitHub variable
   `TF_VAR_BACKUP_ACCOUNT_VAULT_ARN`, so each session's backup plan copies there too.
5. In the next session, start a snapshot backup on demand and check its copy jobs: the copy to the backup account must
   be "Completed".

## 8. Taking staging down

Run the **Staging teardown** workflow (no approval), or `scripts/staging_teardown.sh` with your SSO profile. At 22:00
Windhoek time it runs by itself when the leftover check finds staging still up. In this order, because Karpenter's
nodes and the claims' volumes are not in OpenTofu's state, and the gateway's pods are registered in the target group
by the AWS Load Balancer Controller:

1. Argo CD stops syncing every Application, so nothing deleted comes back.
2. A session's own pods (the database consoles and the load generator, section 5), then the services' applications
   (the gateway, the three services, Keycloak, the database bootstrap). The controller,
   still running, deregisters the gateway's pods and removes its TargetGroupBinding; the script waits until the binding
   is gone and the target group has no target. The load balancer, its target group and its security groups are
   OpenTofu's (ADR 0057); no controller made a DNS record.
3. The platform (Kafka) and observability applications.
4. The nodes: PodDisruptionBudgets are removed, then the NodePool and EC2NodeClass, and Karpenter drains and
   terminates its instances and removes its instance profile while it still runs on the system nodes. The script
   waits until none of its instances is left.
5. What section 5's experiments made inside OpenTofu's VPC: the restore drill's instance
   (`freightflow-staging-<db>-restored`, deleted without a final snapshot) and, if a zone experiment died before its
   own cleanup, its deny-all network ACL (tag `purpose=chaos`), its subnets given back to the VPC's default ACL first.
6. `tofu destroy`, which must leave staging's state empty.
7. What OpenTofu never knew: the volumes the claims left (`reclaimPolicy: Retain`, tagged `environment=staging`), and
   `/aws/eks/freightflow-staging/cluster` if EKS recreated it from logs in flight.
8. The leftover check (`scripts/staging_leftovers.py`): everything tagged `environment=staging`, and every EC2
   instance, volume, network interface, load balancer and log group, tagged or not, in eu-central-1 and eu-west-1.
   It fails on anything not in this table:

| Expected leftover | Why | Until |
| --- | --- | --- |
| Recovery points tagged for staging, in the locked vaults | Vault Lock, compliance mode: nobody, root included, deletes one before its lifecycle ends (ADR 0056) | 7 days (continuous, and a session's on-demand snapshots and their copies), 14 (scheduled snapshot copies) |
| RDS automated backups replicated to eu-west-1 | replication keeps them for their retention | 7 days |
| A secret scheduled for deletion | deleted asynchronously | minutes |
| A KMS key pending deletion | none of staging's own; listed only if one is ever scheduled | 30 days; not billed meanwhile |

The run's summary has the timings and the table of what remains; the artifact has `destroy.log`.

What the standing root keeps is tagged `environment=standing` and is not a leftover: the zone (0.50 USD a month), the
two keys, the three secrets, the topic, the budget and the vaults with their recovery points
(docs/benchmarks/cloud-cost.md).

## 9. Back to nothing

Only when no session will follow, and once the vaults are empty (their recovery points' lifecycles ended, 14 days
after the last session): a locked vault holding anything cannot be deleted.

```sh
cd infra/aws/standing && tofu destroy           # the zone, keys (30 days' wait), vaults, secrets, topic, budget
```

Remove the NS records for `staging.freightflow` at name.com. Then the bootstrap, whose bucket holds every state; the
state moves back to a local file first, because the bucket is about to go:

```sh
cd infra/aws/bootstrap
cp bootstrap_override.tf.example bootstrap_override.tf
tofu init -migrate-state                        # answer yes: copy the state from S3 to bootstrap.tfstate
bucket=$(tofu output -raw state_bucket)
# The bucket is versioned: every version and delete marker must go before it can.
aws s3api delete-objects --bucket "$bucket" --delete "$(aws s3api list-object-versions --bucket "$bucket" \
  --query '{Objects: [Versions[], DeleteMarkers[]][][].{Key: Key, VersionId: VersionId}}' --output json)"
tofu destroy
rm bootstrap_override.tf bootstrap.tfstate bootstrap.tfstate.backup backend.hcl
```

The state key is scheduled for deletion (30 days). Then the GitHub variables, secrets and environments of step 1 can
go, and the account itself can be closed (Account, Close account) or kept with nothing billable in it.
