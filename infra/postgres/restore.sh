#!/bin/sh
# Restores this database from the object store (ADR 0046, docs/runbooks/restore.md). Runs as a one-off container on
# the stopped database's volume, with the service's own configuration:
#
#   docker compose stop banking-service banking-db
#   docker compose run --rm --no-deps --entrypoint /bin/sh banking-db /etc/freightflow/postgres/restore.sh \
#     --type=time "--target=2026-11-27 10:15:00+00" --target-action=promote
#   docker compose up -d --wait banking-db banking-service
#
# Without --type it restores to the last archived WAL segment. --delta reuses the files that are already right, so
# a restore onto an existing volume copies only what changed.
#
# It then recovers here, on the container's socket only, and finishes only once the new timeline is protected:
# `pgbackrest check` has archived a segment of it, and it has a full backup of its own. Until then a second loss of
# the volume would restore the old timeline's backup and replay what this restore rolled back: PostgreSQL takes the
# old timeline's segment when the new one's is not in the archive, and goes on past the switch point (ADR 0046). So
# a recovery that pauses or shuts down at its target, instead of promoting, is refused.
set -eu
. /etc/freightflow/postgres/backup.sh
[ -n "$STANZA" ] || { echo "restore: PGBACKREST_STANZA is not set"; exit 1; }
for option in "$@"; do
  case "$option" in
    --target-action=pause | --target-action=shutdown)
      echo "restore: $option leaves the new timeline unprotected; restore with --target-action=promote"
      exit 1 ;;
  esac
done
backup_config /tls/ca.pem
backup restore --delta "$@"
echo "restore: $STANZA restored ($*); recovering to the target"

SOCKET=/var/run/postgresql
LOG=/tmp/restore-recovery.log
sql() {
  psql -h "$SOCKET" -U "$POSTGRES_USER" -d "$POSTGRES_DB" -qtAXc "$1"
}
stop_server() {
  pg_ctl -D "$PGDATA" -m fast -w -t 300 stop > /dev/null 2>&1 || true
}
fail() {
  echo "restore: $1"
  tail -n 40 "$LOG" 2> /dev/null || true
  stop_server
  exit 1
}

# No TCP, no TLS: nothing but this script reaches it. Archiving on, as start.sh runs it, for the new timeline's WAL.
pg_ctl -D "$PGDATA" -l "$LOG" -w -t 1800 start -o "-c listen_addresses='' -c unix_socket_directories=$SOCKET \
  -c shared_buffers=${POSTGRES_SHARED_BUFFERS:-32MB} -c hba_file=/etc/freightflow/postgres/pg_hba.conf \
  -c archive_mode=on -c archive_timeout=${ARCHIVE_TIMEOUT_SECONDS:-60} \
  -c \"archive_command=pgbackrest --config=$BACKUP_CONF --stanza=$STANZA archive-push %p\"" > /dev/null \
  || fail "the database did not start to recover"

deadline=$(( $(date +%s) + 1800 ))
until [ "$(sql "SELECT pg_is_in_recovery()" 2> /dev/null)" = f ]; do
  [ "$(date +%s)" -lt "$deadline" ] || fail "recovery did not finish within 30 minutes"
  if [ "$(sql "SELECT pg_get_wal_replay_pause_state()" 2> /dev/null)" = paused ]; then
    fail "recovery paused at its target instead of promoting"
  fi
  sleep 1
done
timeline="$(sql "SELECT timeline_id FROM pg_control_checkpoint()")"
echo "restore: $STANZA recovered and promoted to timeline $timeline"

# Switches the WAL segment and waits until the archive has it: the new timeline's history file and first segment.
backup check > /dev/null || fail "the new timeline's WAL did not reach the archive"
backup backup --type=full > /dev/null || fail "the full backup on the new timeline failed"
echo "restore: $STANZA protected: timeline $timeline archived, with a full backup of its own"
pg_ctl -D "$PGDATA" -m fast -w -t 300 stop > /dev/null || fail "the database did not stop cleanly"
echo "restore: done; start the database"
