#!/bin/sh
# Does archive_timeout bound what a lost volume costs (ADR 0046)? Postgres 17 (the image start.sh runs on), WAL
# archived by cp, archive_timeout 60 s, checkpoint_timeout left at its default of 300 s. A row written every 2 s, and
# every 5 s one sample of pg_stat_archiver and of the .ready files in pg_wal/archive_status, for each case:
#
#   start            a new cluster, started and written to
#   promoted         restored to a point in time and promoted, as restore 1 of the drill, then written to
#   promoted-ckpt    the same, with one CHECKPOINT once the promotion is done (start.sh's fix)
#
#   sh benchmarks/archive-timeout/probe.sh <out dir> [seconds, default 420]
#
# Writes <out>/<case>.csv and <out>/<case>.log (the server's log). Needs Docker.
set -eu
OUT="$1"
SECONDS_TO_RUN="${2:-420}"
IMAGE="postgres:17-alpine@sha256:f9cf3e1f0066f0eb0c48707d864f0ac5941e9ff454a072077d97a4d278d07d73"
HERE="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"

for case in start promoted promoted-ckpt; do
  docker run --rm -v "$HERE/case.sh:/case.sh:ro" -v "$OUT:/out" --entrypoint sh "$IMAGE" \
    /case.sh "$case" "$SECONDS_TO_RUN" &
done
wait
for case in start promoted promoted-ckpt; do
  echo "== $case: first and last samples, and each change of last_archived_wal"
  awk -F, 'NR == 1 { print; next } $5 != last { print; last = $5 }' "$OUT/$case.csv"
done
