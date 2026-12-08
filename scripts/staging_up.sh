#!/usr/bin/env bash
# Brings staging up from nothing to a passing smoke test (ADR 0066, docs/deployment.md step 3), timing each phase into
# $OUT/up.md (docs/benchmarks/cloud-up-down.md):
#
#   1. Preflight: the standing root is in place (zone, a certificate with at least 14 days left, the alerts topic,
#      the secrets filled by hand), so nothing stops half way for a step by hand.
#   2. tofu apply.
#   3. The environment's addresses (deploy/environments/staging/aws.yaml) from the outputs. Every session's apply
#      makes new ARNs, so when they changed the file is committed and pushed to main, where Argo CD reads it: with
#      PUSH_ADDRESSES=1 (the session workflow, which runs in the approved staging environment), or by hand otherwise.
#   4. Argo CD installed, the project and staging's root applied.
#   5. Every Application synced and healthy.
#   6. The smoke test and the invariant audit through the public edge, as the Staging workflow runs them.
#
# Needs: aws, kubectl, helm, python3, curl, git, and tofu or $TOFU_IMAGE (with docker); credentials allowed to apply
# (the owner's, or freightflow-ci-apply in the staging environment); the TF_VAR_* staging needs; TF_STATE_BUCKET or a
# backend.hcl.
set -euo pipefail
# shellcheck source=scripts/lib/staging.sh
source "$(dirname "$0")/lib/staging.sh"
: > "$OUT/phases.tsv"

ZONE="${ZONE:-staging.freightflow.mrparata.codes}"
EDGE="https://api.${ZONE}"
ARGO_CD_CHART_VERSION="10.20.4"

phase "Preflight: the standing root"
cert="$(aws acm list-certificates --region "$REGION" --certificate-statuses ISSUED \
  --query "CertificateSummaryList[?DomainName=='${ZONE}'].CertificateArn | [0]" --output text)"
[[ "$cert" == arn:* ]] || die "no issued certificate for ${ZONE}: apply infra/aws/standing first"
not_after="$(aws acm describe-certificate --region "$REGION" --certificate-arn "$cert" --query Certificate.NotAfter --output text)"
python3 - "$not_after" <<'PY' || die "the certificate expires within 14 days: tofu apply -replace=aws_acm_certificate.this in infra/aws/standing"
import sys
from datetime import datetime, timedelta, timezone
not_after = datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00"))
sys.exit(0 if not_after - datetime.now(timezone.utc) > timedelta(days=14) else 1)
PY
aws sns get-topic-attributes --region "$REGION" \
  --topic-arn "$(aws sns list-topics --region "$REGION" --query "Topics[?ends_with(TopicArn, ':${CLUSTER}-alerts')].TopicArn | [0]" --output text)" \
  > /dev/null || die "no alerts topic ${CLUSTER}-alerts: apply infra/aws/standing first"
for secret in smtp alerting dcsa/carrier-kalahari-freight; do
  versions="$(aws secretsmanager list-secret-version-ids --region "$REGION" --secret-id "freightflow/${ENVIRONMENT}/${secret}" \
    --query 'length(Versions)' --output text 2>/dev/null || echo 0)"
  [[ "$versions" != "0" ]] || die "freightflow/${ENVIRONMENT}/${secret} has no value yet (docs/deployment.md, step 2)"
done

phase "tofu apply"
tofu_init
tofu_run apply -input=false -no-color -auto-approve -lock-timeout=5m > "$OUT/apply.log" 2>&1 \
  || { tail -n 40 "$OUT/apply.log" >&2; die "tofu apply; see $OUT/apply.log"; }
tofu_run output -json > "$OUT/outputs.json"

phase "The addresses into git"
python3 "$ROOT/scripts/aws_values.py" "$ENVIRONMENT" "$OUT/outputs.json"
rm -f "$OUT/outputs.json"
addresses="deploy/environments/${ENVIRONMENT}/aws.yaml"
if git -C "$ROOT" diff --quiet -- "$addresses"; then
  log "aws.yaml unchanged"
elif [[ "${PUSH_ADDRESSES:-0}" == 1 ]]; then
  "$ROOT/deploy/check-environment.sh" "$ENVIRONMENT" > "$OUT/check-environment.log" 2>&1 \
    || { tail -n 30 "$OUT/check-environment.log" >&2; die "the new addresses do not render; see $OUT/check-environment.log"; }
  git -C "$ROOT" add -- "$addresses"
  git -C "$ROOT" commit -q -m "chore(deploy): ${ENVIRONMENT}'s addresses for the session of $(date -u +%Y-%m-%d)" \
    -m "Written by scripts/staging_up.sh from the apply's outputs: addresses and ARNs only (ADR 0066)."
  git -C "$ROOT" push -q origin HEAD:main
  log "aws.yaml pushed to main"
else
  die "aws.yaml changed: commit and push it to main, then run this again (it skips what is done)"
fi

phase "Argo CD and staging's root"
aws eks update-kubeconfig --region "$REGION" --name "$CLUSTER" > /dev/null
helm upgrade --install argo-cd argo-cd --repo https://argoproj.github.io/argo-helm --version "$ARGO_CD_CHART_VERSION" \
  --namespace argocd --create-namespace -f "$ROOT/deploy/argocd/argo-cd.yaml" --wait --timeout 10m > /dev/null
kubectl apply -f "$ROOT/deploy/argocd/project.yaml" -f "$ROOT/deploy/argocd/${ENVIRONMENT}/root.yaml" > /dev/null

phase "Every application synced and healthy"
expected="$(find "$ROOT/deploy/argocd/${ENVIRONMENT}/apps" -name '*.yaml' | wc -l)"
deadline=$(( $(date +%s) + 3600 ))
while :; do
  states="$(kubectl -n argocd get applications -o jsonpath='{range .items[*]}{.metadata.name} {.status.sync.status} {.status.health.status}{"\n"}{end}' 2>/dev/null || true)"
  total="$(grep -c . <<<"$states" || true)"
  ready="$(grep -c ' Synced Healthy$' <<<"$states" || true)"
  # The root counts too: every app under it, and itself.
  if (( total >= expected + 1 && ready == total )); then break; fi
  (( $(date +%s) >= deadline )) && { printf '%s\n' "$states" >&2; die "not all applications healthy after 60 minutes"; }
  sleep 20
done
log "$ready applications synced and healthy"

phase "Smoke test and invariant audit through the edge"
for _ in $(seq 1 60); do
  curl -fsS -o /dev/null "$EDGE/realms/freightflow/.well-known/openid-configuration" && break
  sleep 10
done
mkdir -p "$ROOT/secrets"
( umask 077
  aws secretsmanager get-secret-value --region "$REGION" --secret-id "freightflow/${ENVIRONMENT}/keycloak/realm" \
    --query SecretString --output text \
    | python3 -c 'import json, sys; [print(f"{k}={v}") for k, v in sorted(json.load(sys.stdin).items())]' \
    > "$ROOT/secrets/keycloak.env" )
trap 'rm -f "$ROOT/secrets/keycloak.env"' EXIT
export FREIGHTFLOW_TARGET=remote GATEWAY_URL="$EDGE" KEYCLOAK_URL="$EDGE" KEYCLOAK_WEB_ORIGIN="$EDGE"
"$ROOT/scripts/smoke_test.sh" > "$OUT/smoke.log" 2>&1 || { tail -n 30 "$OUT/smoke.log" >&2; die "smoke test; see $OUT/smoke.log"; }
tail -n 1 "$OUT/smoke.log" >&2
python3 "$ROOT/scripts/audit_invariants.py" --json "$OUT/invariants.json" > "$OUT/audit.log" 2>&1 \
  || { tail -n 30 "$OUT/audit.log" >&2; die "invariant audit; see $OUT/audit.log"; }
phase

timings "Bring-up of ${ENVIRONMENT}, $(date -u +%Y-%m-%d)" > "$OUT/up.md"
cat "$OUT/up.md"
