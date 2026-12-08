# shellcheck shell=bash
# Shared by scripts/staging_up.sh and scripts/staging_teardown.sh (ADR 0066). Sourced, not run.
#
# OpenTofu runs as `tofu` when it is installed, or from $TOFU_IMAGE (CI pins it by digest) with the caller's AWS
# credentials and TF_VAR_* passed through. Each phase's start and end go to $OUT/phases.tsv, from which the scripts
# write their timing tables (docs/benchmarks/cloud-up-down.md).

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
REGION="${REGION:-eu-central-1}"
ENVIRONMENT="${ENVIRONMENT:-staging}"
CLUSTER="freightflow-${ENVIRONMENT}"
STACK="$ROOT/infra/aws/environments/${ENVIRONMENT}"
OUT="${OUT:-$ROOT/session-out}"
mkdir -p "$OUT"

log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die() { log "FAIL $*"; exit 1; }

tofu_run() {
  if [[ -n "${TOFU_IMAGE:-}" ]]; then
    local envs=() name
    for name in $(compgen -e | grep -E '^(AWS_|TF_VAR_|TF_IN_AUTOMATION$)'); do envs+=(-e "$name"); done
    docker run --rm -v "$ROOT:/w" -w "/w/infra/aws/environments/${ENVIRONMENT}" "${envs[@]}" "$TOFU_IMAGE" "$@"
  else
    (cd "$STACK" && tofu "$@")
  fi
}

tofu_init() {
  if [[ -n "${TF_STATE_BUCKET:-}" ]]; then
    tofu_run init -input=false -lockfile=readonly -backend-config="bucket=${TF_STATE_BUCKET}" -backend-config="region=${REGION}" > /dev/null
  else
    tofu_run init -input=false -lockfile=readonly -backend-config=backend.hcl > /dev/null
  fi
}

PHASE_NAME=""
PHASE_START=0
phase() {
  local now
  now="$(date +%s)"
  if [[ -n "$PHASE_NAME" ]]; then
    printf '%s\t%s\t%s\n' "$PHASE_NAME" "$PHASE_START" "$now" >> "$OUT/phases.tsv"
  fi
  PHASE_NAME="${1:-}"
  PHASE_START="$now"
  [[ -n "$PHASE_NAME" ]] && log "== $PHASE_NAME"
  return 0
}

# phases.tsv as a Markdown table, with the total from the first start to the last end.
timings() {
  local title="$1"
  python3 - "$OUT/phases.tsv" "$title" <<'PY'
import sys
rows = [line.rstrip("\n").split("\t") for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
def mmss(seconds): return f"{seconds // 60}:{seconds % 60:02d}"
print(f"## {sys.argv[2]}\n")
print("| Phase | Duration (m:ss) |")
print("| --- | ---: |")
for name, start, end in rows:
    print(f"| {name} | {mmss(int(end) - int(start))} |")
if rows:
    print(f"| **Total** | **{mmss(int(rows[-1][2]) - int(rows[0][1]))}** |")
PY
}

cluster_exists() {
  aws eks describe-cluster --region "$REGION" --name "$CLUSTER" > /dev/null 2>&1
}

# Waits until a command prints nothing, up to $2 seconds.
wait_empty() {
  local what="$1" timeout="$2" out
  shift 2
  local deadline=$(( $(date +%s) + timeout ))
  while :; do
    out="$("$@" 2>/dev/null || true)"
    [[ -z "$out" ]] && return 0
    (( $(date +%s) >= deadline )) && { log "still there after ${timeout}s: $what"; printf '%s\n' "$out" >&2; return 1; }
    sleep 15
  done
}
