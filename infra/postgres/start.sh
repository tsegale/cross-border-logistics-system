#!/bin/sh
# Postgres with TLS from the internal CA (ADR 0039), for every database container.
#
# The agent's key is 0640 in the postgres group, which Postgres refuses ("private key file has group or world
# access"): this copies it, with the certificate and the root, to 0600 files the server owns, then starts Postgres
# with TLS required (pg_hba.conf: hostssl only). When the agent renews the certificate, the copies are refreshed and
# the configuration reloaded: Postgres re-reads its certificate and key on a reload, and connections already open
# keep the old one.
#
# With PGBACKREST_STANZA set, it also archives every WAL segment to the object store and takes base backups
# (ADR 0046): a full one at start when the stanza has none, then one every BACKUP_INTERVAL_SECONDS.
# archive_timeout bounds the data a lost volume can cost to that many seconds of commits (the RPO). The stanza is
# created before the server that archives starts, a new volume being initialised first without archiving (init.sh),
# so archive-push succeeds from the first segment.
#
# Once the server takes writes, roles.sh sets up the superuser and the owner (ADR 0048); the healthcheck passes only
# after it has, and the backups start only then.
set -eu
. /etc/freightflow/postgres/backup.sh

SOURCE="${TLS_SOURCE:-/tls}"
TARGET="${TLS_TARGET:-/var/lib/postgresql/tls}"
CHECK="${TLS_CHECK_SECONDS:-60}"
ROLES_READY=/var/run/postgresql/freightflow-roles-ready

copy_certificates() {
  mkdir -p "$TARGET"
  for file in cert.pem key.pem ca.pem; do
    cp "$SOURCE/$file" "$TARGET/$file.new"
    chmod 0600 "$TARGET/$file.new"
    mv -f "$TARGET/$file.new" "$TARGET/$file"
  done
}

watch_certificates() {
  while sleep "$CHECK"; do
    if ! cmp -s "$SOURCE/cert.pem" "$TARGET/cert.pem"; then
      copy_certificates
      if pg_ctl reload -D "$PGDATA" > /dev/null; then
        echo "postgres tls: certificate renewed, configuration reloaded"
      fi
    fi
  done
}

sql() {
  psql -h /var/run/postgresql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -qtAXc "$1"
}

# The timeline of the latest backup's first WAL segment, and the cluster's, both as 8 hex digits.
backup_timeline() {
  backup info --output=json | grep -o '"start":"[0-9A-F]\{24\}"' | tail -1 | cut -c10-17
}

current_timeline() {
  psql -h /var/run/postgresql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAXc \
    "SELECT lpad(upper(to_hex(timeline_id)), 8, '0') FROM pg_control_checkpoint()"
}

# Retried until it succeeds: a database recovering from a restore is read-only until it is promoted.
#
# Then one CHECKPOINT. The checkpointer bounds its sleep by archive_timeout only outside recovery, and the server
# starts it during recovery (crash recovery, a restore, even the moment a clean start takes), so its first sleep is a
# whole checkpoint_timeout (300 s), and nothing wakes it when recovery ends: until then no segment is switched by
# time, however much is written. A requested checkpoint wakes it, and from then on archive_timeout holds
# (PostgreSQL 17, src/backend/postmaster/checkpointer.c; docs/benchmarks/restore.md).
roles_loop() {
  until pg_isready -q -h /var/run/postgresql && sh /etc/freightflow/postgres/roles.sh; do sleep 3; done
  until sql CHECKPOINT; do sleep 3; done
  touch "$ROLES_READY"
}

backup_loop() {
  until [ -f "$ROLES_READY" ]; do sleep 2; done
  # A second start finds the stanza; an archive that does not match this cluster fails here, loudly.
  backup stanza-create > /dev/null || echo "backup: stanza-create failed for $STANZA"
  if ! backup info --output=json | grep -q '"label"'; then
    backup backup --type=full > /dev/null && echo "backup: first full backup of $STANZA taken" \
      || echo "backup: the first full backup of $STANZA failed"
  elif [ "$(backup_timeline)" != "$(current_timeline)" ]; then
    # A point-in-time restore promoted a new timeline. Until it has a backup of its own, a later restore starts
    # from the old timeline's backup, and if the new timeline's WAL is not yet archived, it replays the history
    # this restore rolled back (ADR 0046).
    backup backup --type=full > /dev/null && echo "backup: full backup of $STANZA taken on its new timeline" \
      || echo "backup: the full backup of $STANZA on its new timeline failed"
  fi
  while sleep "${BACKUP_INTERVAL_SECONDS:-86400}"; do
    backup backup --type=full > /dev/null && echo "backup: full backup of $STANZA taken" \
      || echo "backup: the full backup of $STANZA failed"
  done
}

copy_certificates
watch_certificates &
rm -f "$ROLES_READY"

# A new volume's superuser gets a password nobody keeps: it logs in only over the socket (pg_hba.conf, ADR 0048),
# and the image refuses to initialise without one. The volume is initialised here, by a temporary server that does
# not archive, before roles_loop starts, so that roles_loop's CHECKPOINT reaches the server that stays.
if [ ! -s "$PGDATA/PG_VERSION" ]; then
  POSTGRES_PASSWORD="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
  export POSTGRES_PASSWORD
  bash /etc/freightflow/postgres/init.sh -c "shared_buffers=${POSTGRES_SHARED_BUFFERS:-32MB}" \
    -c hba_file=/etc/freightflow/postgres/pg_hba.conf
fi
roles_loop &

if [ -n "$STANZA" ]; then
  backup_config "$TARGET/ca.pem"
  # Offline, from the data directory: the stanza exists before the first segment is pushed, so archive-push does not
  # fail at start and leave the archiver backing off. backup_loop creates it online if the store was not up.
  backup stanza-create --no-online > /dev/null || echo "backup: stanza-create before start failed for $STANZA"
  backup_loop &
  set -- -c archive_mode=on \
    -c "archive_command=pgbackrest --config=$BACKUP_CONF --stanza=$STANZA archive-push %p" \
    -c "archive_timeout=${ARCHIVE_TIMEOUT_SECONDS:-60}" "$@"
fi

# Shared buffers are shared memory, which no page cache gives back: Postgres's default of 128 MB would fill a 128 MiB
# container. A quarter of the container's limit (ADR 0029), set per database in compose.
exec docker-entrypoint.sh postgres \
  -c "shared_buffers=${POSTGRES_SHARED_BUFFERS:-32MB}" \
  -c ssl=on \
  -c ssl_cert_file="$TARGET/cert.pem" \
  -c ssl_key_file="$TARGET/key.pem" \
  -c ssl_ca_file="$TARGET/ca.pem" \
  -c ssl_min_protocol_version=TLSv1.2 \
  -c hba_file=/etc/freightflow/postgres/pg_hba.conf \
  "$@"
