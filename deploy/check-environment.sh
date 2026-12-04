#!/usr/bin/env bash
# What Argo CD would apply to an environment, checked before it can (ADR 0060). For each of the environment's
# Applications that deploys one of this repository's charts, the chart is rendered with the Application's own value
# files, and then:
#
#   - every image is pinned by a real digest (image@sha256:<64 hex>): promotion is by digest, never by tag, and a
#     placeholder never reaches a cluster;
#   - every database admits its services' connections at their most replicas (scripts/connection_budget.py);
#   - every manifest validates against the Kubernetes schemas and, for the operators' kinds, their CRDs' schemas
#     (kubeconform, strict: an unknown field is an error, not ignored).
#
#   deploy/check-environment.sh staging        # needs helm and docker
set -euo pipefail

ENVIRONMENT="${1:?usage: check-environment.sh <environment>}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APPS="$ROOT/deploy/argocd/$ENVIRONMENT/apps"
# RENDER_DIR keeps the rendered manifests (CI scans them with Trivy); otherwise a temporary directory.
if [[ -n "${RENDER_DIR:-}" ]]; then
  OUT="$RENDER_DIR"
  mkdir -p "$OUT"
else
  OUT="$(mktemp -d)"
  trap 'rm -rf "$OUT"' EXIT
fi
KUBECONFORM=ghcr.io/yannh/kubeconform:v0.8.0-alpine@sha256:6b90a5f23d846140ce0194fe050b1995e546eba938f3a6bf10c039dd5e24588f
CRDS='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

[[ -d "$APPS" ]] || { echo "check-environment: no $APPS" >&2; exit 2; }
failed=0
for app in "$APPS"/*.yaml; do
  chart="$(sed -n 's|^    path: deploy/charts/||p' "$app")"
  [[ -n "$chart" ]] || continue
  name="$(basename "$app" .yaml)"
  values=()
  while read -r file; do
    values+=(-f "$ROOT/deploy/charts/$chart/$file")
  done < <(sed -n '/valueFiles:/,/^  [a-z]/s|^        - ||p' "$app")
  helm dependency build "$ROOT/deploy/charts/$chart" > /dev/null
  if ! helm template "$name" "$ROOT/deploy/charts/$chart" -n freightflow "${values[@]}" > "$OUT/$name.yaml" 2> "$OUT/$name.err"; then
    echo "FAIL $name: does not render"; cat "$OUT/$name.err"; failed=1; continue
  fi
  # Images: every one by a real digest.
  while read -r image; do
    if [[ ! "$image" =~ @sha256:[0-9a-f]{64}$ ]]; then
      echo "FAIL $name: image not pinned by a digest: $image"; failed=1
    fi
  done < <(grep -E '^\s+image: ' "$OUT/$name.yaml" | sed -E 's/^\s+image: //; s/"//g')
  echo "ok   $name ($chart, $(grep -c '^kind: ' "$OUT/$name.yaml") objects)"
done

echo "Connections at each database's ceiling (ADR 0063):"
LIMITS="$ROOT/deploy/environments/$ENVIRONMENT/connections.yaml"
if [[ -f "$LIMITS" ]]; then
  python3 "$ROOT/scripts/connection_budget.py" --self-test > /dev/null || failed=1
  python3 "$ROOT/scripts/connection_budget.py" --manifests "$OUT" --limits "$LIMITS" || failed=1
else
  echo "FAIL no $LIMITS"; failed=1
fi

echo "Schemas (kubeconform, strict):"
# On stdin, so it runs the same wherever docker's daemon is.
if ! cat "$OUT"/*.yaml | docker run -i --rm "$KUBECONFORM" -strict -summary -output text \
    -schema-location default -schema-location "$CRDS" -; then
  failed=1
fi
exit "$failed"
