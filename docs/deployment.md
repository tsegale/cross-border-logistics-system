# Deploying FreightFlow to AWS

Staging in eu-central-1 (Frankfurt), three zones, from an empty AWS account to a running system and back to
nothing. What is built and why: ADRs 0050 to 0065; what it costs: docs/benchmarks/cloud-cost.md. Production is laid
out beside staging and not applied.

Steps 1 and 2 are run once by a person with their own short-lived credentials (IAM Identity Center); after that CI
plans every pull request and applies main with the owner's approval (`.github/workflows/infra.yml`, ADR 0064). No
credential, password or key is ever typed into a file in this repository, a shell history or a chat.

## Before anything: the account, by hand

Only the owner can do these; none of them costs anything.

1. **The account.** Create it with an address only you read. Give the root user a strong password and MFA (a passkey
   or a hardware key), create no access keys for it, and keep it for the few tasks only root may do.
2. **AWS Organizations**: turn it on from this account, which becomes the management account. IAM Identity Center's
   organization instance needs it, and so does the optional backup account (step 7).
3. **IAM Identity Center** in eu-central-1: a user for yourself with MFA required, a permission set with
   `AdministratorAccess` and a session of at most 4 hours, assigned to this account. Then on your machine
   `aws configure sso` and `aws sso login`; every command below runs with that profile.
4. **Billing access** (Account, "IAM user and role access to Billing information": on), so your Identity Center role
   can read Cost Explorer and the budget. Open Cost Explorer once; it is off until then.
5. **The domain.** `staging.freightflow.mrparata.codes` is delegated from name.com (ADR 0057); you need access to
   `mrparata.codes`'s DNS there for step 2.
6. **The budget's addresses** (`budget_emails`): the addresses that receive the budget's and the alarms' mails. They
   go in the gitignored `terraform.tfvars` and in a GitHub secret, never in git.

## 0. Before anything is billed

Every apply of a billable root is preceded by its cost: `infracost breakdown` over
`infra/aws/environments/<env>` with `infracost.tfvars` (the full environment) and `scaled-down.tfvars`, using
`infra/aws/infracost-usage.yml`. The owner decides from those two numbers. Infracost's CLI 2.22.1 cannot scan this
repository on Windows (docs/benchmarks/cloud-cost.md); run it on Linux or macOS, or read the CI job's comment on the
pull request. The estimate from AWS's price list is in docs/benchmarks/cloud-cost.md.

Tools: OpenTofu 1.13.11, the AWS CLI v2, kubectl, Helm 4.3.2, Python 3.

## 1. State and CI roles (once per account)

The bootstrap creates the bucket every state lives in, its own included, so its first apply has nowhere to put its
state but a local file. A gitignored override switches it to a local backend for that apply; then the state moves
into the bucket, under `bootstrap/terraform.tfstate`, and the local file is deleted.

```sh
cd infra/aws/bootstrap
cp bootstrap_override.tf.example bootstrap_override.tf   # a local backend, for this first apply only
tofu init && tofu apply                                  # state in bootstrap.tfstate (gitignored)
tofu output                      # state_bucket, state_key_arn, plan_role_arn, apply_role_arn, verify_role_arn

# Into the bucket it just made: the override goes, the S3 backend in main.tf takes over.
rm bootstrap_override.tf
printf 'bucket = "%s"\nregion = "eu-central-1"\n' "$(tofu output -state=bootstrap.tfstate -raw state_bucket)" > backend.hcl
tofu init -migrate-state -backend-config=backend.hcl     # answer yes: copy bootstrap.tfstate to S3
tofu plan                                                # "No changes": the state in S3 is the same one
rm bootstrap.tfstate bootstrap.tfstate.backup
```

From then on the bootstrap is planned and applied like the environments, with `tofu init -backend-config=backend.hcl`,
its state locked by a lock file in the bucket. Its state holds no secret (a bucket, a key, roles, the OIDC provider),
so it has the bucket's encryption with the state key and no OpenTofu encryption block, whose key this root creates.

Copy `backend.hcl` (gitignored) to `infra/aws/environments/staging/backend.hcl`: the same bucket, another key.

Then GitHub (Settings of the repository), which turns on the AWS jobs of `.github/workflows/infra.yml` and
`staging.yml` (ADR 0064); until then they skip and say so:

| Where | Name | Value |
| --- | --- | --- |
| Variable | `AWS_PLAN_ROLE_ARN`, `AWS_APPLY_ROLE_ARN`, `AWS_VERIFY_ROLE_ARN` | the bootstrap's outputs |
| Variable | `TF_STATE_BUCKET` | `state_bucket` |
| Variable | `TF_VAR_OWNER`, `TF_VAR_MONTHLY_BUDGET_USD` | as in `terraform.tfvars` |
| Variable | `TF_VAR_CLUSTER_ADMIN_ARNS` | the list as JSON, e.g. `["arn:...:role/freightflow-ci-apply", "arn:...:role/<your SSO role>"]` |
| Secret | `TF_VAR_BUDGET_EMAILS` | the budget alert addresses as JSON (a person's address: a secret, never a variable) |
| Variable | `TF_VAR_BACKUP_ACCOUNT_VAULT_ARN` | optional: the backup account's vault (step 7); unset or empty means none |
| Secret | `INFRACOST_API_KEY` | Infracost Cloud, Org settings, API key (CLI 2's `auth login` gives none); the cost difference on pull requests |
| Environment | `staging` | required reviewer: you; deployment branches: `main` only |
| Environment | `staging-verify` | deployment branches: `main` only; no reviewer (it reads the demo logins, changes nothing) |

## 2. The environment

```sh
cd infra/aws/environments/staging
cp terraform.tfvars.example terraform.tfvars      # gitignored: owner, budget, budget e-mails, cluster admins
tofu init -backend-config=backend.hcl
tofu plan -out=staging.tfplan && tofu apply staging.tfplan
```

The first apply stops at the certificate's validation until the zone is delegated: add the four `name_servers`
outputs as NS records for `staging.freightflow` at name.com, then apply again.

## 3. The three secrets only you can fill

OpenTofu creates them empty (`tofu output secrets_to_fill`); everything else is generated (ADR 0060).

- `freightflow/staging/smtp`: `{"username": "...", "password": "..."}`, Amazon SES SMTP credentials (SES console,
  SMTP settings). The zone is already an SES identity, its DKIM records in Route 53 (ADR 0065); in the SES sandbox mail
  goes only to verified addresses, so verify your on-call address there, or request production access.
- `freightflow/staging/alerting`: `{"to": "..."}`, where Alertmanager mails alerts (ADR 0065).
- `freightflow/staging/dcsa/carrier-kalahari-freight`: `{"secret": "..."}`, the Notification-Signature key agreed
  with the carrier (ADR 0037).

Put each from a file only you can read, then delete the file:

```sh
aws secretsmanager put-secret-value --secret-id freightflow/staging/smtp --secret-string file://smtp.json
```

The CloudWatch alarms' topic mails the budget addresses a subscription confirmation after the apply: click its link,
or the alarms (ADR 0065, docs/runbooks/cloud-alarms.md) reach nobody.

## 4. The environment's addresses into git

```sh
tofu output -json > /tmp/staging-outputs.json
python scripts/aws_values.py staging /tmp/staging-outputs.json     # writes deploy/environments/staging/aws.yaml
```

Commit `aws.yaml` (addresses and ARNs only, no secret). `deploy/check-environment.sh staging` must pass.

## 5. Argo CD, then everything else from git

```sh
aws eks update-kubeconfig --name freightflow-staging --region eu-central-1
helm install argo-cd argo-cd --repo https://argoproj.github.io/argo-helm --version 10.20.4 \
  --namespace argocd --create-namespace -f deploy/argocd/argo-cd.yaml
kubectl apply -f deploy/argocd/project.yaml -f deploy/argocd/staging/root.yaml
```

Argo CD then syncs in waves (ADR 0060): itself, the operators, the platform and the secrets, each database's owner
role, Keycloak, and the services, each after its migrate Job. Watch it with
`kubectl -n argocd port-forward svc/argo-cd-argocd-server 8443:443`; the initial admin password is in the
`argocd-initial-admin-secret` Secret, read it with kubectl and do not copy it anywhere.

First sync, check once: every `*-db-bootstrap` Job completed. If one fails on `GRANT pg_monitor`, RDS's master user
lacks ADMIN on `pg_monitor` (ADR 0060's open point); record what RDS gives and adjust the bootstrap.

## 6. A deploy

Promotion is a commit: the new image index's digest (CI's `image-<service>` artifact on main) in
`deploy/environments/staging/<service>.yaml`. Argo CD applies it; reverting the commit rolls it back.

## 7. Optional: a backup account (ADR 0056)

The only copy that survives this account being closed is one in another account. Without one, skip this step.

1. In Organizations, create a member account for backups only; reach it through Identity Center like this one.
2. In the management account, AWS Backup, Settings: turn on **cross-account backup**. Only the management account can.
3. In the backup account, in eu-central-1: a customer managed KMS key, and a backup vault encrypted with it, locked in
   compliance mode (the same 7 and 35 days as `modules/backup`). Give the vault an access policy that allows
   `backup:CopyIntoBackupVault` to this account (`arn:aws:iam::<this account>:root`), and nothing else.
4. Here, set `backup_account_vault_arn` to that vault's ARN in `terraform.tfvars` (and as `TF_VAR_BACKUP_ACCOUNT_VAULT_ARN`
   in GitHub's variables), then plan and apply. The environment's key then lets the backup account use it
   (`BackupAccountCopiesRecoveryPoints`), which AWS Backup requires for a copy encrypted with a customer managed key,
   and the daily snapshot rule copies there too.
5. The next morning, check AWS Backup's copy jobs in this account: the copy to the backup account must be
   "Completed".

## 8. Taking staging down

In this order. Karpenter's nodes and the Kubernetes volumes are not in OpenTofu's state, so the cluster must remove
them itself before it goes.

```sh
aws eks update-kubeconfig --name freightflow-staging --region eu-central-1

# 1. Argo CD stops putting things back.
kubectl -n argocd patch application staging --type json -p '[{"op":"remove","path":"/spec/syncPolicy"}]'
for app in $(kubectl -n argocd get applications -o name); do
  kubectl -n argocd patch "$app" --type json -p '[{"op":"remove","path":"/spec/syncPolicy"}]'
done

# 2. The volumes' ids, kept: every class is reclaimPolicy Retain, so each EBS volume outlives its claim.
kubectl get pv -o custom-columns=VOLUME:.spec.csi.volumeHandle --no-headers > staging-volumes.txt

# 3. The workloads, then the nodes Karpenter made: deleting the NodePool and EC2NodeClass makes Karpenter drain and
#    terminate its instances and remove its instance profile, while it still runs on the system nodes.
kubectl -n argocd delete application api-gateway banking-service logistics-service notification-service \
  keycloak telemetry observability kube-prometheus-stack loki tempo platform --wait
kubectl -n argocd delete application nodes --wait
kubectl get nodeclaims                     # none left; repeat until so
```

Then the infrastructure:

```sh
cd infra/aws/environments/staging
tofu destroy
```

What `tofu destroy` cannot remove, and why:

| Left behind | Why | Until | Then |
| --- | --- | --- | --- |
| Recovery points in the `*-primary` and `*-copy` vaults | Vault Lock, compliance mode: nobody, root included, deletes one before its lifecycle ends (ADR 0056) | 7 days (continuous), 14 (snapshot copies) | They expire; run `tofu destroy` again, which deletes the empty vaults and the keys |
| The two vaults and both KMS keys | AWS deletes a vault only when it is empty; the keys are kept while a vault depends on them | as above | the second `tofu destroy` |
| RDS final snapshots (`freightflow-staging-<db>-final`) | `skip_final_snapshot = false`: the last state of each database is kept | until deleted | `aws rds delete-db-snapshot --db-snapshot-identifier <id>` for each, when no longer wanted; one to keep must be copied with a key that stays, because the second `tofu destroy` schedules the environment's key for deletion and 30 days later the snapshot cannot be read |
| RDS retained automated backups, here and in eu-west-1 | `delete_automated_backups = false` | their retention period (7 days) | nothing; or `aws rds delete-db-instance-automated-backup` |
| The EBS volumes in `staging-volumes.txt` | `reclaimPolicy: Retain` | until deleted | `aws ec2 delete-volume --volume-id <id>` for each, after checking it is `available` |
| KMS keys, after the second destroy | scheduled for deletion, 30 days' wait; not billed while pending | 30 days | nothing |

EKS can recreate its control plane's log group (`/aws/eks/freightflow-staging/cluster`) from logs still in flight
while the cluster is deleted, untagged: `aws logs describe-log-groups --log-group-name-prefix /aws/eks/freightflow-staging`
finds it, and `aws logs delete-log-group` removes it.

The NS records for `staging.freightflow` at name.com point nowhere once the zone is gone: remove them there.

Check nothing billable is left: Cost Explorer the next day, and
`aws resourcegroupstaggingapi get-resources --tag-filters Key=service,Values=freightflow --region eu-central-1` (and
`--region eu-west-1`) lists only what the table above expects.

## 9. Back to nothing: the bootstrap

Only when no environment is left, since every state lives in its bucket. The state moves back to a local file first,
because the bucket is about to go.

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
