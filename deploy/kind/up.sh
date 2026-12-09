#!/usr/bin/env bash
# The charts on kind (Phase 8, section 2): a three-zone cluster, the operators AWS staging runs (cert-manager, Strimzi,
# the Keycloak Operator), the platform, Keycloak and the four services from deploy/charts with
# deploy/environments/kind, every FreightFlow image from a local registry by digest. RDS and ElastiCache are stood in
# for by the freightflow-kind chart. Then the smoke test runs against it (scripts/smoke_test.sh, FREIGHTFLOW_TARGET).
#
#   deploy/kind/up.sh            # needs docker, kind, kubectl, helm, python3; secrets/ from scripts/generate_secrets.py
#   deploy/kind/up.sh --down     # deletes the cluster and the registry
#
# The migrate Job before each service: on AWS Argo CD orders it by sync wave; here each service is installed with no
# replicas, its Job awaited, then scaled up, which is the same order.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CLUSTER=freightflow
NS=freightflow
REGISTRY=kind-registry
REG=localhost:5001
ENV="$ROOT/deploy/environments/kind"
REGISTRY_IMAGE=registry:3.0.0@sha256:6c5666b861f3505b116bb9aa9b25175e71210414bd010d92035ff64018f9457e
CERT_MANAGER=v1.21.3
STRIMZI=1.3.1
KEYCLOAK=26.8.2

log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*"; }

if [[ "${1:-}" == --down ]]; then
  kind delete cluster --name "$CLUSTER" || true
  docker rm -f "$REGISTRY" > /dev/null 2>&1 || true
  exit 0
fi

[[ -d "$ROOT/secrets" ]] || { echo "up.sh: no secrets/; run python scripts/generate_secrets.py first" >&2; exit 1; }

log "registry and cluster"
docker inspect "$REGISTRY" > /dev/null 2>&1 \
  || docker run -d --restart=always -p 127.0.0.1:5001:5000 --name "$REGISTRY" "$REGISTRY_IMAGE" > /dev/null
kind get clusters | grep -qx "$CLUSTER" || kind create cluster --config "$ROOT/deploy/kind/cluster.yaml" --wait 180s
docker network connect kind "$REGISTRY" 2> /dev/null || true
# Each node pulls localhost:5001 from the registry container (containerd's certs.d, cluster.yaml).
for node in $(kind get nodes --name "$CLUSTER"); do
  docker exec "$node" mkdir -p "/etc/containerd/certs.d/${REG}"
  printf '[host."http://%s:5000"]\n' "$REGISTRY" | docker exec -i "$node" cp /dev/stdin "/etc/containerd/certs.d/${REG}/hosts.toml"
done

# Built here, pushed, and referred to by the digest the registry answers: kind deploys by digest, as AWS does.
declare -A DIGEST
# A build is bounded and tried twice: a dependency download that stalls inside it otherwise holds the job to its
# limit with no output. A failed attempt prints the tail of its log.
build() {
  local name="$1" context="$2"
  # CI loads the services' images from its build cache first (.github/actions/kind-images): those are not built again.
  if [[ -n "${CI:-}" ]] && docker image inspect "${REG}/freightflow-${name}:kind" > /dev/null 2>&1; then
    log "image ${name}: loaded from CI's build cache"
  else
    build_image "$name" "$context"
  fi
  docker push -q "${REG}/freightflow-${name}:kind" > /dev/null
  DIGEST[$name]="$(docker inspect --format '{{index .RepoDigests 0}}' "${REG}/freightflow-${name}:kind" | sed 's/.*@//')"
  log "image ${name} ${DIGEST[$name]}"
}
build_image() {
  local name="$1" context="$2" attempt buildlog
  buildlog="$(mktemp)"
  for attempt in 1 2; do
    if timeout 15m docker build --progress=plain -t "${REG}/freightflow-${name}:kind" "$context" > "$buildlog" 2>&1; then
      break
    fi
    log "image ${name}: build attempt ${attempt} failed or took over 15 min"
    tail -40 "$buildlog" >&2
    if [[ "$attempt" == 2 ]]; then
      rm -f "$buildlog"
      exit 1
    fi
  done
  rm -f "$buildlog"
}
log "images"
for service in api-gateway banking-service logistics-service notification-service; do
  build "$service" "$ROOT/$service"
done
build keycloak "$ROOT/infra/keycloak"
build postgres "$ROOT/infra/postgres"

log "operators: cert-manager ${CERT_MANAGER}, Strimzi ${STRIMZI}, Keycloak ${KEYCLOAK}"
helm upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager --version "$CERT_MANAGER" \
  --namespace cert-manager --create-namespace --set crds.enabled=true --wait --timeout 10m
helm upgrade --install strimzi oci://quay.io/strimzi-helm/strimzi-kafka-operator --version "$STRIMZI" \
  --namespace strimzi --create-namespace --set watchAnyNamespace=true \
  --set 'extraEnvs[0].name=STRIMZI_POD_SECURITY_PROVIDER_CLASS' --set 'extraEnvs[0].value=restricted' \
  --wait --timeout 10m
# The operator's own kustomization (cluster-wide): it sets the namespace and the role bindings' subjects.
kubectl create namespace keycloak-operator --dry-run=client -o yaml | kubectl apply -f -
kubectl apply --server-side -k "https://github.com/keycloak/keycloak-k8s-resources//kubernetes/cluster-wide?ref=${KEYCLOAK}"
kubectl -n keycloak-operator rollout status deployment/keycloak-operator --timeout=5m

log "namespace ${NS}: Pod Security Standards restricted, enforced"
kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -
kubectl label namespace "$NS" --overwrite pod-security.kubernetes.io/enforce=restricted \
  pod-security.kubernetes.io/warn=restricted

log "secrets from secrets/ (on AWS, External Secrets from Secrets Manager)"
s() { cat "$ROOT/secrets/$1"; }
secret() { local name="$1"; shift; kubectl -n "$NS" create secret generic "$name" "$@" --dry-run=client -o yaml | kubectl apply -f -; }
for db in banking logistics notification; do
  secret "${db}-db-owner" --from-literal=username="$db" --from-literal=password="$(s "${db}_db_password")"
  secret "${db}-db-app" --from-literal=password="$(s "${db}_db_app_password")"
done
secret keycloak-db-owner --from-literal=username=keycloak --from-literal=password="$(s keycloak_db_password)"
secret db-monitoring --from-literal=password="$(s db_monitoring_password)"
secret logistics-client --from-literal=secret="$(s logistics_client_secret)"
secret dcsa-carrier --from-literal=secret="$(s dcsa_carrier_secret)"
secret smtp --from-literal=password="$(s smtp_password)"
realm_args=()
while IFS='=' read -r key value; do
  [[ "$key" == KEYCLOAK_* ]] && realm_args+=("--from-literal=${key}=${value}")
done < "$ROOT/secrets/keycloak.env"
secret keycloak-realm "${realm_args[@]}" --from-literal=KEYCLOAK_WEB_ORIGIN=http://127.0.0.1:3000

log "scripts compose mounts from infra/, as ConfigMaps"
configmap() { kubectl -n "$NS" create configmap "$1" "${@:2}" --dry-run=client -o yaml | kubectl apply -f -; }
configmap postgres-scripts --from-file="$ROOT/infra/postgres"
configmap redis-scripts --from-file="$ROOT/infra/redis"
configmap mailpit-scripts --from-file="$ROOT/infra/mailpit"
configmap partner-simulator-app --from-file="$ROOT/infra/partners"

chart() { helm dependency build "$ROOT/deploy/charts/$1" > /dev/null 2>&1 || true; }

log "platform: the internal CA, Kafka and its users"
helm upgrade --install platform "$ROOT/deploy/charts/freightflow-platform" -n "$NS" -f "$ENV/platform.yaml" --wait
kubectl wait clusterissuer/freightflow-internal --for=condition=Ready --timeout=5m
kubectl -n "$NS" wait kafka/freightflow --for=condition=Ready --timeout=15m
kubectl -n "$NS" wait kafkauser --all --for=condition=Ready --timeout=5m

log "stand-ins for RDS and ElastiCache, Mailpit and the partner simulator"
helm upgrade --install stand-ins "$ROOT/deploy/charts/freightflow-kind" -n "$NS" -f "$ENV/kind.yaml" \
  --set images.postgres="${REG}/freightflow-postgres@${DIGEST[postgres]}" --wait --timeout 10m

log "Keycloak and the realm"
helm upgrade --install keycloak "$ROOT/deploy/charts/freightflow-keycloak" -n "$NS" -f "$ENV/keycloak.yaml" \
  --set image="${REG}/freightflow-keycloak@${DIGEST[keycloak]}"
kubectl -n "$NS" wait keycloak/keycloak --for=condition=Ready --timeout=15m
kubectl -n "$NS" wait keycloakrealmimport/freightflow --for=condition=Done --timeout=10m

service() {
  local name="$1" replicas="$2"
  chart "$name"
  helm upgrade --install "$name" "$ROOT/deploy/charts/$name" -n "$NS" -f "$ENV/$name.yaml" \
    --set image.repository="${REG}/freightflow-${name}" --set image.digest="${DIGEST[$name]}" \
    --set replicas="$replicas" "${@:3}"
}
log "services: each migrate Job first, then its pods"
for name in banking-service logistics-service notification-service; do
  service "$name" 0
done
for name in banking-service logistics-service notification-service; do
  kubectl -n "$NS" wait "job/${name}-migrate" --for=condition=Complete --timeout=10m
  service "$name" 1
done
service api-gateway 1
for name in banking-service logistics-service notification-service api-gateway; do
  kubectl -n "$NS" rollout status "deployment/${name}" --timeout=15m
done
log "up: kubectl -n ${NS} port-forward svc/api-gateway 8080:8080 8085:8085, then FREIGHTFLOW_TARGET=kubernetes scripts/smoke_test.sh"
