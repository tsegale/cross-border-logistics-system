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
#   5. tofu destroy, which must leave the state empty. What outlives a session (the zone, the certificate, the keys,
#      the locked vaults, the secrets filled by hand) is infra/aws/standing's and untouched.
#   6. What OpenTofu never knew: the volumes the claims left (StorageClass Retain, tagged environment=staging) and the
#      control plane's log group should EKS have recreated it.
#   7. The leftover check (scripts/staging_leftovers.py) against the table of expected leftovers.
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
