# Deploying FreightFlow to AWS

Staging in eu-central-1 (Frankfurt), three zones. What is built and why: ADRs 0050 to 0060. Production is laid out
beside staging and not applied.

Nothing here is applied by CI until section 3's workflows exist; until then every step is run by a person with
their own short-lived credentials (AWS IAM Identity Center). No credential, password or key is ever typed into a
file in this repository, a shell history or a chat.

## 0. Before anything is billed

Every apply of a billable root is preceded by its cost: `infracost breakdown` over
`infra/aws/environments/<env>` with `infracost.tfvars` (the full environment) and `scaled-down.tfvars`, using
`infra/aws/infracost-usage.yml`. The owner decides from those two numbers.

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
| Secret | `INFRACOST_API_KEY` | from `infracost auth login`; the cost difference on pull requests |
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

## 7. Taking staging down

Delete the Applications (`kubectl -n argocd delete application staging`, which prunes everything it made), then
`tofu destroy`. Backup recovery points stay in their locked vaults until their minimum retention (ADR 0056), and
Kafka's volumes are kept (`reclaimPolicy: Retain`) until deleted by hand.
