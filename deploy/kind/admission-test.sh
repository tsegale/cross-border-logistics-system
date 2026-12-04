#!/usr/bin/env bash
# The signed-image policy at the cluster's door (ADR 0061), tested on kind: Kyverno with deploy/charts/freightflow-
# policies, then pods created with --dry-run=server, which runs every admission webhook and stores nothing.
#
#   admitted  the image staging runs (deploy/environments/staging), by digest, signed by CI on main
#   refused   the same image by tag
#   admitted  an image the policy does not cover (busybox, by digest)
#   refused   the same signed image once the policy expects another workflow's signature: the check can fail
#
#   deploy/kind/admission-test.sh      # needs kubectl and helm against a cluster; reaches ghcr.io and rekor
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
KYVERNO_CHART=3.10.0     # Kyverno v1.20.0
NS=admission-test
DIGEST="$(sed -n 's/^  digest: //p' "$ROOT/deploy/environments/staging/banking-service.yaml")"
SIGNED="ghcr.io/tsegale/freightflow-banking-service@${DIGEST}"
OTHER=busybox:1.37@sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec
failed=0

log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*"; }

log "Kyverno ${KYVERNO_CHART}: the admission controller only"
helm upgrade --install kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version "$KYVERNO_CHART" \
  --namespace kyverno --create-namespace --wait --timeout 10m \
  --set admissionController.replicas=1 --set backgroundController.enabled=false \
  --set cleanupController.enabled=false --set reportsController.enabled=false > /dev/null

# Kyverno's own webhook validates the policy, and may not answer for a few seconds after its pods are Ready: the
# install is tried again for up to two minutes before it counts as a failure.
policy() {
  local output
  for _ in $(seq 1 24); do
    if output="$(helm upgrade --install policies "$ROOT/deploy/charts/freightflow-policies" "$@" 2>&1)"; then
      return 0
    fi
    sleep 5
  done
  printf '%s\n' "$output" >&2
  return 1
}

# expect <admitted|refused> <description> <image>: one pod, created with --dry-run=server. The webhook may need a few
# seconds after a policy change, so an answer that differs from the expectation is asked again before it counts.
expect() {
  local want="$1" what="$2" image="$3" got output
  for _ in $(seq 1 12); do
    if output="$(kubectl -n "$NS" run probe --image="$image" --restart=Never --dry-run=server -o name 2>&1)"; then
      got=admitted
    else
      got=refused
    fi
    [[ "$got" == "$want" ]] && break
    sleep 5
  done
  if [[ "$got" == "$want" ]]; then
    log "ok   ${what}: ${got}"
  else
    log "FAIL ${what}: ${got}, expected ${want}"
    printf '%s\n' "$output" | tail -3
    failed=1
  fi
}

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - > /dev/null
log "policy: signed by ci.yml on main"
policy
expect admitted "staging's banking-service image, by digest" "$SIGNED"
expect refused "the same image by tag" "ghcr.io/tsegale/freightflow-banking-service:latest"
expect admitted "an image the policy does not cover" "$OTHER"

log "policy: expects another workflow's signature"
policy --set signer.subject=https://github.com/tsegale/cross-border-logistics-system/.github/workflows/live-apis.yml@refs/heads/main
expect refused "staging's image, signed by ci.yml, not by live-apis.yml" "$SIGNED"

policy
kubectl delete namespace "$NS" --wait=false > /dev/null
exit "$failed"
