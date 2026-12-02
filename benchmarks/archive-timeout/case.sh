#!/bin/sh
# One case of probe.sh, inside the Postgres image: case.sh <case> <seconds>. Started as root, it runs itself as the
# postgres user, writing in the container, and copies the results to /out (a host directory postgres may not write).
set -eu
if [ "$(id -u)" = 0 ]; then
  mkdir -p /tmp/out
  chown postgres /tmp/out
  status=0
  "$(command -v gosu || command -v su-exec)" postgres sh /case.sh "$@" || status=$?
  cp /tmp/out/* /out/
  chmod a+r /out/*
  exit "$status"
fi
CASE="$1"
SECONDS_TO_RUN="$2"
export PGHOST=/tmp PGUSER=postgres PGDATABASE=postgres
A=/tmp/archive
P=/tmp/primary
B=/tmp/base
D="$P"
mkdir -p "$A"
initdb -D "$P" -U postgres > /dev/null 2>&1

conf() {
  cat >> "$1/postgresql.conf" <<EOF
listen_addresses=''
unix_socket_directories='/tmp'
archive_mode=on
archive_command='cp %p $A/%f'
archive_timeout=60
log_checkpoints=on
log_min_messages=debug1
EOF
}

conf "$P"
pg_ctl -D "$P" -l "/tmp/out/$CASE.log" -w start > /dev/null
psql -qc "CREATE TABLE t (id bigserial, at timestamptz DEFAULT now())"

if [ "$CASE" != start ]; then
  # Restore 1 of the drill: a base backup, writes before and after T, then a restore to T, promoted.
  pg_basebackup -D "$B" -X fetch -c fast
  psql -qc "INSERT INTO t DEFAULT VALUES"
  target="$(psql -tAc "SELECT now()")"
  sleep 2
  psql -qc "INSERT INTO t DEFAULT VALUES"
  psql -qtAc "SELECT pg_switch_wal()" > /dev/null
  sleep 3
  pg_ctl -D "$P" -w stop > /dev/null
  D=/tmp/restored
  cp -a "$B" "$D"
  cat >> "$D/postgresql.conf" <<EOF
restore_command='cp $A/%f %p'
recovery_target_time='$target'
recovery_target_action=promote
EOF
  touch "$D/recovery.signal"
  pg_ctl -D "$D" -l "/tmp/out/$CASE.log" -w start > /dev/null
  until [ "$(psql -tAc 'SELECT pg_is_in_recovery()')" = f ]; do sleep 0.2; done
  if [ "$CASE" = promoted-ckpt ]; then psql -qc CHECKPOINT; fi
fi

echo "seconds,timeline,current_wal,archived_count,last_archived_wal,last_archived_time,failed_count,last_failed_wal,last_failed_time,ready" \
  > "/tmp/out/$CASE.csv"
started="$(date +%s)"
next_sample=0
while :; do
  elapsed=$(( $(date +%s) - started ))
  [ "$elapsed" -le "$SECONDS_TO_RUN" ] || break
  psql -qc "INSERT INTO t DEFAULT VALUES"
  if [ "$elapsed" -ge "$next_sample" ]; then
    ready="$(ls "$D/pg_wal/archive_status" | sed -n 's/\.ready$//p' | tr '\n' ' ')"
    psql -tAc "SELECT $elapsed, (SELECT timeline_id FROM pg_control_checkpoint()),
                      pg_walfile_name(pg_current_wal_insert_lsn()), archived_count,
                      coalesce(last_archived_wal, '-'), coalesce(to_char(last_archived_time, 'HH24:MI:SS'), '-'),
                      failed_count, coalesce(last_failed_wal, '-'),
                      coalesce(to_char(last_failed_time, 'HH24:MI:SS'), '-'), '$ready'
                 FROM pg_stat_archiver" -F, >> "/tmp/out/$CASE.csv"
    next_sample=$(( next_sample + 5 ))
  fi
  sleep 2
done
pg_ctl -D "$D" -w stop > /dev/null
