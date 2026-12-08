#!/usr/bin/env bash
# Takes staging down to the expected leftovers (ADR 0066, docs/deployment.md step 8), in the order that leaves nothing
# outside OpenTofu's state behind:
#
#   1. Argo CD stops syncing, so nothing deleted comes back.
#   2. The services' applications go first, while the AWS Load Balancer Controller still runs: it deregisters the
#      gateway's pods from the target group and removes its TargetGroupBinding. Waits until the binding is gone and
#      the target group has no target (the load balancer and target group themselves are OpenTofu's, ADR 0057).
#   3. The platform (Kafka) and observability applications, which own every volume claim.
#   4. The nodes: deleting the NodePool and EC2NodeClass makes Karpenter drain and terminate its instances and remove
#      its instance profile, while it still runs on the system nodes. Waits until no Karpenter instance is left.
#   5. What section 5's experiments made in OpenTofu's VPC: the restore drill's instance, a zone experiment's network
#      ACL left behind.
#   6. tofu destroy, which must leave the state empty. What outlives a session (the zone, the certificate, the keys,
#      the locked vaults, the secrets filled by hand) is infra/aws/standing's and untouched.
#   7. What OpenTofu never knew: the volumes the claims left (StorageClass Retain, tagged environment=staging) and the
#      control plane's log group should EKS have recreated it.
#   8. The leftover check (scripts/staging_leftovers.py) against the table of expected leftovers.
#
# Each phase is timed into $OUT/teardown.md (docs/benchmarks/cloud-up-down.md). Safe to run again after a failure, and
# on an environment that is already down: each step skips what is not there.
#
# Needs: aws, kubectl, python3, and tofu or $TOFU_IMAGE (with docker); credentials of the owner or of
# freightflow-ci-teardown, which must be one of the cluster's admin entries (TF_VAR_cluster_admin_arns); the TF_VAR_*
# staging needs; TF_STATE_BUCKET or a backend.hcl.
set -euo pipefail
# shellcheck source=scripts/lib/staging.sh
source "$(dirname "$0")/lib/staging.sh"
: > "$OUT/phases.tsv"

SERVICES=(api-gateway banking-service logistics-service notification-service keycloak db-bootstrap)
PLATFORM=(platform telemetry observability kube-prometheus-stack loki tempo)

apps_present() {
  local app
  for app in "$@"; do
    kubectl -n argocd get application "$app" -o name 2>/dev/null || true
  done
}

delete_apps() {
  local present
  present="$(apps_present "$@")"
  [[ -z "$present" ]] && { log "none left: $*"; return 0; }
  # shellcheck disable=SC2086
  kubectl -n argocd delete $present --wait=true --timeout=20m
}

# Called through wait_empty.
# shellcheck disable=SC2329
karpenter_instances() {
  aws ec2 describe-instances --region "$REGION" \
    --filters "Name=tag:karpenter.sh/nodepool,Values=*" "Name=tag:environment,Values=${ENVIRONMENT}" \
              "Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down" \
    --query 'Reservations[].Instances[].InstanceId' --output text
}

phase "OpenTofu init"
tofu_init
target_group="$(tofu_run output -raw target_group_arn 2>/dev/null || true)"

if cluster_exists; then
  aws eks update-kubeconfig --region "$REGION" --name "$CLUSTER" > /dev/null

  phase "Argo CD stops syncing"
  for app in $(kubectl -n argocd get applications -o name 2>/dev/null); do
    kubectl -n argocd patch "$app" --type merge -p '{"spec":{"syncPolicy":null}}' > /dev/null
  done

  phase "Services removed, the gateway deregistered"
  # A session's own pods first (the database consoles, the load generator: scripts/cluster.py, cloud_knee.py), which no
  # application owns.
  kubectl -n freightflow delete pods,jobs,secrets,configmaps,networkpolicies \
    -l 'freightflow.dev/purpose in (session-console,load-generator)' --ignore-not-found --wait=false > /dev/null 2>&1 || true
  delete_apps "${SERVICES[@]}"
  wait_empty "TargetGroupBindings" 600 kubectl get targetgroupbindings.elbv2.k8s.aws -A -o name
  if [[ "$target_group" == arn:* ]]; then
    wait_empty "targets in $target_group" 600 aws elbv2 describe-target-health --region "$REGION" \
      --target-group-arn "$target_group" --query 'TargetHealthDescriptions[].Target.Id' --output text
  fi

  phase "Platform and observability removed"
  delete_apps "${PLATFORM[@]}"

  phase "Karpenter's nodes removed"
  # Nothing left to protect: a PodDisruptionBudget would only hold a drain that the deletion of the cluster makes moot.
  kubectl delete poddisruptionbudgets --all-namespaces --all --wait=false > /dev/null 2>&1 || true
  delete_apps nodes
  wait_empty "NodeClaims" 1200 kubectl get nodeclaims.karpenter.sh -o name
  wait_empty "Karpenter's instances" 600 karpenter_instances
else
  log "no cluster $CLUSTER: skipping the Kubernetes steps"
fi

# Section 5's experiments make two things OpenTofu never knows, both inside its VPC, so they go before its destroy: the
# restore drill's instance (scripts/chaos_cloud.py pitr-restore) and, should a zone experiment have died before its own
# cleanup, its deny-all network ACL (tag purpose=chaos), whose subnets go back to the VPC's default ACL first.
phase "What the experiments made"
for restored in $(aws rds describe-db-instances --region "$REGION" \
    --query "DBInstances[?starts_with(DBInstanceIdentifier, '${CLUSTER}-') && ends_with(DBInstanceIdentifier, '-restored')].DBInstanceIdentifier" \
    --output text); do
  log "deleting the restore drill's instance $restored"
  aws rds delete-db-instance --region "$REGION" --db-instance-identifier "$restored" --skip-final-snapshot \
    --delete-automated-backups > /dev/null 2>&1 || true
  aws rds wait db-instance-deleted --region "$REGION" --db-instance-identifier "$restored"
done
for acl in $(aws ec2 describe-network-acls --region "$REGION" \
    --filters "Name=tag:purpose,Values=chaos" "Name=tag:environment,Values=${ENVIRONMENT}" \
    --query 'NetworkAcls[].NetworkAclId' --output text); do
  vpc="$(aws ec2 describe-network-acls --region "$REGION" --network-acl-ids "$acl" --query 'NetworkAcls[0].VpcId' --output text)"
  default="$(aws ec2 describe-network-acls --region "$REGION" --filters "Name=vpc-id,Values=$vpc" "Name=default,Values=true" \
    --query 'NetworkAcls[0].NetworkAclId' --output text)"
  for association in $(aws ec2 describe-network-acls --region "$REGION" --network-acl-ids "$acl" \
      --query 'NetworkAcls[0].Associations[].NetworkAclAssociationId' --output text); do
    aws ec2 replace-network-acl-association --region "$REGION" --association-id "$association" \
      --network-acl-id "$default" > /dev/null
  done
  log "deleting the zone experiment's network ACL $acl"
  aws ec2 delete-network-acl --region "$REGION" --network-acl-id "$acl"
done

phase "tofu destroy"
set +e
tofu_run destroy -input=false -no-color -auto-approve -lock-timeout=5m > "$OUT/destroy.log" 2>&1
destroy_status=$?
set -e
tail -n 20 "$OUT/destroy.log" >&2
remaining="$(tofu_run state list 2>/dev/null | grep -v '^data\.' || true)"
if (( destroy_status != 0 )) || [[ -n "$remaining" ]]; then
  printf '%s\n' "$remaining" >&2
  die "tofu destroy (exit $destroy_status) left resources in the state; see $OUT/destroy.log, then run this again"
fi

phase "What OpenTofu never knew"
for volume in $(aws ec2 describe-volumes --region "$REGION" \
    --filters "Name=tag:environment,Values=${ENVIRONMENT}" "Name=status,Values=available" \
    --query 'Volumes[].VolumeId' --output text); do
  log "deleting volume $volume (a claim's, reclaimPolicy Retain)"
  aws ec2 delete-volume --region "$REGION" --volume-id "$volume"
done
eks_log_groups="$(aws logs describe-log-groups --region "$REGION" --log-group-name-prefix "/aws/eks/${CLUSTER}/" \
  --query 'logGroups[].logGroupName' --output text)"
if [[ -n "$eks_log_groups" ]]; then
  log "deleting /aws/eks/${CLUSTER}/cluster, recreated by EKS after its deletion"
  aws logs delete-log-group --region "$REGION" --log-group-name "/aws/eks/${CLUSTER}/cluster"
fi

phase "Leftover check"
check_status=0
python3 "$ROOT/scripts/staging_leftovers.py" --environment "$ENVIRONMENT" --report "$OUT/leftovers.md" || check_status=$?
phase

{
  timings "Teardown of ${ENVIRONMENT}, $(date -u +%Y-%m-%d)"
  echo
  echo "### What remains"
  echo
  cat "$OUT/leftovers.md"
} > "$OUT/teardown.md"
cat "$OUT/teardown.md"
exit "$check_status"
