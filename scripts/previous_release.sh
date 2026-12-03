#!/usr/bin/env bash
# The previous release on the new schema (ADR 0062): what a rolling update runs for a few minutes, proven before it
# happens. The migrate containers are built from this checkout and run first, as the migrate Jobs do before a rollout
# (ADR 0048); then the services start from the images the previous release published, by digest, and that release's
# own demo seed and smoke test run against them through the gateway. A migration the previous release cannot live
# beside fails here, not in a rollout.
#
#   scripts/previous_release.sh [base]     # base: a revision on main, default origin/main
#
# The previous release is the newest commit on the base's first-parent history whose four service images are on GHCR
# (CI's publish job tags each index with its commit).
set -euo pipefail

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPTS/.." && pwd)"
BASE="${1:-origin/main}"
OWNER="${GITHUB_REPOSITORY_OWNER:-tsegale}"
SERVICES=(api-gateway banking-service logistics-service notification-service)
declare -A MIGRATE=([banking-service]=banking-migrate [logistics-service]=logistics-migrate
                    [notification-service]=notification-migrate)
cd "$ROOT"

log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*"; }

digest() {
  docker buildx imagetools inspect "$1" --format '{{json .Manifest}}' 2> /dev/null \
    | python3 -c 'import json, sys; print(json.load(sys.stdin)["digest"])'
}

previous=""
for sha in $(git rev-list --first-parent -n 30 "$BASE"); do
  if digest "ghcr.io/${OWNER}/freightflow-${SERVICES[0]}:${sha}" > /dev/null; then
    previous="$sha"
    break
  fi
done
[[ -n "$previous" ]] || { echo "previous_release: no published release in the last 30 commits of $BASE" >&2; exit 1; }

# Run either way: with no new migration it still proves the published release starts on this checkout's stack.
added="$(git diff --name-only --diff-filter=A "$previous" HEAD -- '*/src/main/resources/db/migration/V*.sql')"
log "previous release ${previous:0:12}; migrations added since: ${added:-none}"

# Compose override: the services from the previous release, the migrate containers from this checkout.
{
  echo "# Written by scripts/previous_release.sh: release ${previous} on this checkout's schema (ADR 0062)."
  echo "services:"
  for service in "${SERVICES[@]}"; do
    reference="ghcr.io/${OWNER}/freightflow-${service}@$(digest "ghcr.io/${OWNER}/freightflow-${service}:${previous}")"
    printf '  %s:\n    image: %s\n    build: !reset null\n    pull_policy: always\n' "$service" "$reference"
    if [[ -n "${MIGRATE[$service]:-}" ]]; then
      printf '  %s:\n    image: freightflow-%s-next\n    build: ./%s\n    pull_policy: build\n' \
        "${MIGRATE[$service]}" "$service" "$service"
    fi
  done
} > compose.previous.yml
cat compose.previous.yml
export COMPOSE_FILE=docker-compose.yml:compose.previous.yml

log "migrate (this checkout), then the previous release's services"
docker compose up -d --wait --wait-timeout 900

# That release's own seed and smoke test, beside this checkout's helpers (token.sh, internal_ca.py).
git show "${previous}:scripts/seed_demo.sh" > "$SCRIPTS/.previous_seed_demo.sh"
git show "${previous}:scripts/smoke_test.sh" > "$SCRIPTS/.previous_smoke_test.sh"
trap 'rm -f "$SCRIPTS/.previous_seed_demo.sh" "$SCRIPTS/.previous_smoke_test.sh"' EXIT
log "the previous release's demo seed"
bash "$SCRIPTS/.previous_seed_demo.sh"
log "the previous release's smoke test"
bash "$SCRIPTS/.previous_smoke_test.sh"
log "release ${previous:0:12} runs on this schema"
