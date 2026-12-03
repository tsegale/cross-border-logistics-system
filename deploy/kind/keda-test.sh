#!/usr/bin/env bash
# notification-service's ScaledObject on kind (section 2): KEDA 2.21.1 installed, the chart's keda block switched on,
# then KEDA must read the consumer group's lag from Kafka as notification's own SCRAM user over TLS, verified against
# the internal root: the ScaledObject turns Ready, its HPA exists, and the external metrics API answers with a lag for
# each topic. A wrong password, CA or ACL leaves the ScaledObject not Ready and fails here.
#
#   deploy/kind/keda-test.sh      # after deploy/kind/up.sh, against the same cluster
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
NS=freightflow
KEDA_CHART=2.21.1

log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*"; }

log "KEDA ${KEDA_CHART}"
helm upgrade --install keda keda --repo https://kedacore.github.io/charts --version "$KEDA_CHART" \
  --namespace keda --create-namespace --wait --timeout 10m > /dev/null

log "notification-service scaled by KEDA, one to two replicas"
helm upgrade notification-service "$ROOT/deploy/charts/notification-service" -n "$NS" --reuse-values \
  --set keda.enabled=true --set keda.minReplicas=1 --set keda.maxReplicas=2 --wait --timeout 10m > /dev/null

if ! kubectl -n "$NS" wait scaledobject/notification-service --for=condition=Ready --timeout=5m; then
  kubectl -n "$NS" describe scaledobject/notification-service | tail -30
  kubectl -n keda logs deployment/keda-operator --tail=40 || true
  exit 1
fi
kubectl -n "$NS" get hpa keda-hpa-notification-service

# One metric per trigger, named by KEDA s<index>-kafka-<topic>; each must answer with a number.
failed=0
for index in 0 1; do
  metric="$(kubectl -n "$NS" get scaledobject notification-service \
    -o jsonpath="{.status.externalMetricNames[${index}]}")"
  value="$(kubectl get --raw "/apis/external.metrics.k8s.io/v1beta1/namespaces/${NS}/${metric}?labelSelector=scaledobject.keda.sh%2Fname%3Dnotification-service" \
    | python3 -c 'import json, sys; print(json.load(sys.stdin)["items"][0]["value"])')" || value=""
  if [[ -n "$value" ]]; then
    log "ok   ${metric}: lag ${value}"
  else
    log "FAIL ${metric}: no value"
    failed=1
  fi
done
exit "$failed"
