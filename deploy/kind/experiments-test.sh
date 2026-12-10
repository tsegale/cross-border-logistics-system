#!/usr/bin/env bash
# Section 5's tooling on kind, so a session on staging needs no new code (docs/chaos/cloud-sessions.md): after
# deploy/kind/up.sh, every experiment of scripts/chaos.py --target kind whose fault exists on kind runs for real, the
# in-cluster knee runs one small rate, and every experiment and both sessions run as dry runs.
#
#   1. Dry runs: scripts/chaos.py --target staging --dry-run all, cloud_session.py session-1 and session-2 --dry-run,
#      cloud_knee.py --target staging --dry-run. Each must exit 0 and print every step.
#   2. The cluster as staging runs it where it matters here: two replicas of the gateway and the three services, two
#      Keycloak instances, KEDA scaling notification-service (deploy/kind/keda-test.sh installs it).
#   3. The invariant auditor on Kubernetes, the topics read in a broker pod as the `auditor` KafkaUser.
#   4. The pod and node faults: keycloak-pod-lost, kafka-broker-lost, rollout-under-load,
#      node-drained-during-rollout, keda-scale-up; each must end with the auditor passing and every booking settled
#      (chaos.py's exit code), with its fault having happened as written and no stand-in restarted. No booking
#      of the load inside the cluster may fail. The steady state's failures are reported, not asserted: it reaches the
#      gateway through a port-forward to one pod. The stand-ins (databases, Redis, Mailpit, the partner simulator) are
#      single pods here and off the nodes on staging, so the drains leave them in place (freightflow.dev/stand-in).
#   5. scripts/cloud_knee.py --target kind at 4 bookings a second for 30 s: the Job, its network policies, the summary
#      read back from its log, the drain.
#
#   deploy/kind/experiments-test.sh     # needs kubectl, helm, python3; secrets/ as for up.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
NS=freightflow
OUT="${EXPERIMENTS_OUT:-$ROOT/experiments}"
mkdir -p "$OUT"
log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*"; }

log "dry runs: every experiment, both sessions and the knee, as staging would run them"
# A dry run calls nothing and changes nothing on this machine either: secrets/ and the repository are as before.
before="$(cd "$ROOT" && find secrets -type f -exec sha256sum {} + | sort; git -C "$ROOT" status --porcelain --untracked-files=no)"
python3 "$ROOT/scripts/chaos.py" --target staging --dry-run all > "$OUT/dry-run-experiments.txt"
python3 "$ROOT/scripts/cloud_session.py" session-1 --dry-run > "$OUT/dry-run-session-1.txt"
python3 "$ROOT/scripts/cloud_session.py" session-2 --dry-run > "$OUT/dry-run-session-2.txt"
python3 "$ROOT/scripts/cloud_knee.py" --target staging --dry-run > "$OUT/dry-run-knee.txt"
for name in keda-scale-up rollout-under-load keycloak-pod-lost valkey-primary-lost kafka-broker-lost \
    node-drained-during-rollout rds-failover zone-lost pitr-restore; do
  grep -q "^== ${name} " "$OUT/dry-run-experiments.txt" || { log "FAIL the dry run has no ${name}"; exit 1; }
done
for session in 1 2; do
  grep -q "^dry run: session-${session}, " "$OUT/dry-run-session-${session}.txt" \
    || { log "FAIL session-${session}'s dry run did not finish"; exit 1; }
done
tail -n 1 "$OUT"/dry-run-*.txt
after="$(cd "$ROOT" && find secrets -type f -exec sha256sum {} + | sort; git -C "$ROOT" status --porcelain --untracked-files=no)"
[[ "$before" == "$after" ]] || { log "FAIL a dry run changed secrets/ or the working tree"; diff <(echo "$before") <(echo "$after"); exit 1; }

export FREIGHTFLOW_TARGET=kubernetes
log "two replicas of the gateway (its limits raised, as cloud_ops does) and the services, two Keycloak instances"
helm upgrade api-gateway "$ROOT/deploy/charts/api-gateway" -n "$NS" --reuse-values --set replicas=2 \
  --set env.RATE_LIMIT_BOOKING_RPS=500 --set env.RATE_LIMIT_BOOKING_BURST=1000 \
  --set env.RATE_LIMIT_MONEY_RPS=500 --set env.RATE_LIMIT_MONEY_BURST=1000 --wait --timeout 10m > /dev/null
kubectl -n "$NS" scale deployment banking-service logistics-service --replicas=2
kubectl -n "$NS" patch keycloak keycloak --type merge -p '{"spec":{"instances":2}}'
for deployment in api-gateway banking-service logistics-service; do
  kubectl -n "$NS" rollout status "deployment/$deployment" --timeout=10m
done
kubectl -n "$NS" rollout status statefulset/keycloak --timeout=15m
"$ROOT/deploy/kind/keda-test.sh"

# The gateway through a port-forward that comes back when its pod goes (a drain, a rollout): the steady state and the
# tokens use it. kubectl exits with 1 when its pod goes, which under `set -e` would end the loop, not the round.
pkill -f "port-forward svc/api-gateway" 2> /dev/null || true
( while true; do
    log "port-forward started"
    kubectl -n "$NS" port-forward svc/api-gateway 8080:8080 2>&1 > /dev/null || log "port-forward ended with $?"
    sleep 1
  done ) > "$OUT/port-forward.log" 2>&1 &
forward=$!
# The warnings and errors of every gateway and service pod, followed while it lives: an evicted pod's log goes with it.
mkdir -p "$OUT/logs"
( declare -A followed
  while true; do
    for pod in $(kubectl -n "$NS" get pods --field-selector=status.phase=Running -o name         -l 'app.kubernetes.io/name in (api-gateway,logistics-service,banking-service,notification-service)' || true); do
      [[ -z "${followed[$pod]:-}" ]] || continue
      followed[$pod]=1
      ( kubectl -n "$NS" logs -f --tail=-1 "$pod" 2> /dev/null | grep --line-buffered -E '"(WARN|ERROR)"'           > "$OUT/logs/${pod#pod/}.log" || true ) &
    done
    sleep 5
  done ) 2> /dev/null &
follow=$!
trap 'kill "$forward" "$follow" 2> /dev/null || true; pkill -f "kubectl -n $NS logs -f" 2> /dev/null || true; pkill -f "port-forward svc/api-gateway" 2> /dev/null || true' EXIT
for _ in $(seq 1 60); do curl -sk -o /dev/null https://127.0.0.1:8080 && break; sleep 1; done

log "the auditor on Kubernetes, topics included"
python3 "$ROOT/scripts/audit_invariants.py" --json "$OUT/invariants-before.json" | tee "$OUT/invariants-before.log"
grep -q "records," "$OUT/invariants-before.log" || { log "FAIL the auditor read no topic"; exit 1; }

# The cluster as each experiment leaves it, passed or not: the next one changes it.
state() {
  { kubectl get nodes -o wide; kubectl -n "$NS" get pods -o wide; kubectl -n "$NS" get pdb
    kubectl -n "$NS" get events --sort-by=.lastTimestamp | tail -n 60
    kubectl -n "$NS" describe pods --field-selector=status.phase!=Running 2> /dev/null | tail -n 120
  } > "$OUT/$1-state.txt" 2>&1 || true
}

# The stand-ins' restarts: one that restarts during an experiment fails bookings the fault did not.
standins() {
  kubectl -n "$NS" get pods -l freightflow.dev/stand-in=true --no-headers -o custom-columns='NAME:.metadata.name,RESTARTS:.status.containerStatuses[0].restartCount,LAST:.status.containerStatuses[0].lastState.terminated.reason,EXIT:.status.containerStatuses[0].lastState.terminated.exitCode,AT:.status.containerStatuses[0].lastState.terminated.finishedAt'
}

failed=0
restarts="$(standins)"
for name in keycloak-pod-lost kafka-broker-lost rollout-under-load node-drained-during-rollout keda-scale-up; do
  log "experiment ${name}"
  if ! python3 "$ROOT/scripts/chaos.py" --target kind "$name" --json "$OUT/${name}.json" > "$OUT/${name}.log" 2>&1; then
    log "FAIL ${name}"; tail -n 30 "$OUT/${name}.log"; failed=1
  elif python3 -c 'import json, sys; sys.exit("fault_error" in json.load(open(sys.argv[1])).get("measured", {}))' \
      "$OUT/${name}.json"; then
    log "ok   ${name}"
  else
    # The fault itself did not happen as written: the audit passing proves nothing.
    log "FAIL ${name}: its fault failed"; grep -m 3 "the fault failed" "$OUT/${name}.log" | cut -c1-400; failed=1
  fi
  state "$name"
  if [[ -s "$OUT/${name}.json" ]] && ! python3 - "$OUT/${name}.json" <<'PY'
import json, sys
load = json.load(open(sys.argv[1])).get("measured", {}).get("load", {})
if load.get("failed"):
    sys.exit(f"{load['failed']} bookings failed inside the cluster: {load['failed_by_status']} {load['failed_by_problem']}")
PY
  then
    log "FAIL ${name}: its load inside the cluster"; failed=1
  fi
  now="$(standins)"
  if [[ "$now" != "$restarts" ]]; then
    log "FAIL ${name}: a stand-in restarted or moved during it"; echo "$now"; failed=1
    restarts="$now"
  fi
done

log "the knee's Job, one small rate"
python3 "$ROOT/scripts/cloud_knee.py" --target kind --out "$OUT/knee" --rates 4 --duration 30s --payers 4 --cpu 250m \
  --no-warmup > "$OUT/knee.log" 2>&1 || { log "FAIL the knee"; tail -n 30 "$OUT/knee.log"; failed=1; }
[[ -s "$OUT/knee/knee-4.json" && -s "$OUT/knee/knee.md" ]] || { log "FAIL no knee summary"; failed=1; }

python3 - "$OUT" <<'PY' > "$OUT/summary.md"
import json, sys
from pathlib import Path
out = Path(sys.argv[1])
print("## Section 5's experiments on kind\n")
print("| Experiment | Fault | Bookings in the fault (ok of tried) | Recovered after (s) | In-cluster load failed | Oldest unpublished event (s) | Audit |")
print("| --- | --- | ---: | ---: | ---: | ---: | --- |")
for path in sorted(out.glob("*.json")):
    result = json.loads(path.read_text())
    if "experiment" not in result:
        continue
    during = result["during_fault"]
    load = result.get("measured", {}).get("load", {})
    print(f"| {result['experiment']} | {result['fault'][:90]} | {during['succeeded']} of {during['attempts']} | "
          f"{result['recovered_seconds_after_fault']} | {load.get('failed', '')} | "
          f"{result.get('measured', {}).get('outbox_oldest_unpublished_peak_seconds', '')} | "
          f"{'passed' if result['invariants_hold'] else 'FAILED'} |")
knee = out / "knee" / "knee.md"
if knee.exists():
    print("\n### The knee's Job at 4 bookings a second\n")
    print(knee.read_text())
PY
cat "$OUT/summary.md"
exit "$failed"
