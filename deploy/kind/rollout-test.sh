#!/usr/bin/env bash
# A rolling update under load with no failed request, and the outbox relays correct with several replicas (section 2),
# on kind after deploy/kind/up.sh:
#
#   1. banking, logistics and notification run two replicas each, so every relay and consumer has a rival;
#   2. k6 offers bookings at a constant rate through the gateway (benchmarks/k6/booking_knee.js: each booking holds
#      money in banking through logistics' payment relay, and each step is an event through both outboxes);
#   3. meanwhile each of the three is rolled, one after the other: new pods, readiness, the old ones drained
#      (preStop, graceful shutdown) and stopped;
#   4. then: no booking failed, whatever its status; both outboxes and the payment backlog drained; and the services'
#      invariant audits hold (ADR 0044), which covers a payment captured twice or an event applied twice.
#
#   deploy/kind/rollout-test.sh        # needs kubectl, helm, k6, python3; FREIGHTFLOW_TARGET=kubernetes
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
NS=freightflow
# 8080: tokens are minted through the gateway at the issuer's own address (scripts/keycloak_token.py).
PORT=8080
RATE="${ROLLOUT_RATE:-4}"
DURATION="${ROLLOUT_DURATION:-4m}"
OUT="${ROLLOUT_OUT:-$ROOT/rollout}"
export FREIGHTFLOW_TARGET=kubernetes
mkdir -p "$OUT"

log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*"; }

# The rate limits are the gateway's protection, not what this measures: raised for the run. Bookings at RATE per
# second, and the setup's deposits and approvals, stay far under them.
log "gateway limits raised for the run"
helm upgrade api-gateway "$ROOT/deploy/charts/api-gateway" -n "$NS" --reuse-values \
  --set env.RATE_LIMIT_BOOKING_RPS=500 --set env.RATE_LIMIT_BOOKING_BURST=1000 \
  --set env.RATE_LIMIT_MONEY_RPS=500 --set env.RATE_LIMIT_MONEY_BURST=1000 --wait --timeout 10m > /dev/null

log "two replicas of banking, logistics and notification"
kubectl -n "$NS" scale deployment banking-service logistics-service notification-service --replicas=2
for service in banking-service logistics-service notification-service; do
  kubectl -n "$NS" rollout status "deployment/$service" --timeout=10m
done

# The gateway restarted above, which ended any earlier port-forward to its old pod: this run forwards its own.
pkill -f "port-forward svc/api-gateway" 2> /dev/null || true
kubectl -n "$NS" port-forward svc/api-gateway "$PORT:8080" > "$OUT/port-forward.log" 2>&1 &
forward=$!
trap 'kill "$forward" 2> /dev/null || true' EXIT
for _ in $(seq 1 30); do curl -sk -o /dev/null "https://127.0.0.1:$PORT" && break; sleep 1; done

SSL_CERT_FILE="$(python3 "$ROOT/scripts/internal_ca.py")"
export SSL_CERT_FILE
log "k6: ${RATE} bookings a second for ${DURATION}"
k6 run -q -e BASE_URL="https://127.0.0.1:$PORT" -e RATE="$RATE" -e DURATION="$DURATION" -e PAYERS=8 \
  -e RUN_TAG="rollout-$(date +%s)" -e SUMMARY_FILE="$OUT/k6.json" \
  -e OPERATOR_TOKEN="$("$ROOT/scripts/token.sh" operator)" \
  -e CHECKER_TOKEN="$("$ROOT/scripts/token.sh" second-operator)" \
  -e CUSTOMER_TOKEN="$("$ROOT/scripts/token.sh" customer-namib-exports)" \
  "$ROOT/benchmarks/k6/booking_knee.js" > "$OUT/k6.log" 2>&1 &
k6=$!

# The load runs before the first roll and after the last: setup (accounts, deposits) then a minute of steady state.
sleep 60
for service in logistics-service banking-service notification-service; do
  log "rolling $service under load"
  kubectl -n "$NS" rollout restart "deployment/$service"
  kubectl -n "$NS" rollout status "deployment/$service" --timeout=10m
done
log "all three rolled; waiting for k6"
wait "$k6" || true   # its exit code is its latency thresholds; what counts here is below
tail -20 "$OUT/k6.log"

failed=0
read -r accepted rejected < <(python3 - "$OUT/k6.json" <<'PY'
import json, sys
metrics = json.load(open(sys.argv[1]))["metrics"]
count = lambda name: int(metrics.get(name, {}).get("values", {}).get("count", 0))
print(count("bookings_accepted"), count("bookings_failed"))
PY
)
log "bookings accepted ${accepted}, failed ${rejected}"
if [[ "$accepted" -eq 0 || "$rejected" -ne 0 ]]; then
  log "FAIL a booking failed during the rollouts (or none was made)"
  failed=1
fi

# Everything accepted is paid and published, by whichever replica's relay claimed it.
psql_in() {
  kubectl -n "$NS" exec "statefulset/$1-db" -c postgres -- sh -c "psql -U postgres -d $1 -qtAXc \"$2\""
}
drained=0
for _ in $(seq 1 60); do
  waiting="$(psql_in logistics "SELECT count(*) FROM shipments WHERE status = 'AWAITING_PAYMENT'")"
  logistics_outbox="$(psql_in logistics "SELECT count(*) FROM event_outbox WHERE published_at IS NULL")"
  banking_outbox="$(psql_in banking "SELECT count(*) FROM event_outbox WHERE published_at IS NULL")"
  if [[ "$waiting$logistics_outbox$banking_outbox" == "000" ]]; then
    drained=1
    break
  fi
  sleep 5
done
log "awaiting payment ${waiting}, logistics outbox ${logistics_outbox}, banking outbox ${banking_outbox}"
[[ "$drained" == 1 ]] || { log "FAIL the backlog did not drain within 5 minutes"; failed=1; }

# The services' own audits: a hold captured twice, a payment applied twice or a posting out of balance breaks them.
auditor="$("$ROOT/scripts/token.sh" auditor)"
for path in /api/v1/ledger/invariants /api/v1/logistics/invariants; do
  report="$(curl -fsS --cacert "$SSL_CERT_FILE" -H "Authorization: Bearer $auditor" "https://127.0.0.1:$PORT$path")"
  holds="$(printf '%s' "$report" | python3 -c 'import json, sys; r = json.load(sys.stdin); print(r["holds"]); [print("  ", i["name"], i["violations"]) for i in r["invariants"]]')"
  printf '%s\n' "$holds" > "$OUT/$(basename "$path").txt"
  if [[ "$(head -1 <<<"$holds")" == True ]]; then
    log "ok   ${path}: every invariant holds"
  else
    log "FAIL ${path}"; printf '%s\n' "$holds"; failed=1
  fi
done
{
  echo "## Rolling update under load (kind)"
  echo
  echo "${RATE} bookings/s for ${DURATION}; logistics, banking and notification rolled in turn, two replicas each."
  echo "Accepted ${accepted}, failed ${rejected}; backlog drained: $([[ $drained == 1 ]] && echo yes || echo no)."
} > "$OUT/summary.md"
cat "$OUT/summary.md"
exit "$failed"
