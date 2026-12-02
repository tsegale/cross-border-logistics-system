#!/usr/bin/env bash
# Initialises a new volume as the image's entrypoint would (initdb, the database, /docker-entrypoint-initdb.d), with a
# temporary server that does not archive, and stops there. start.sh then creates the backup stanza before the server
# that archives starts, so archive-push succeeds from the first segment (ADR 0046). The entrypoint is made to be
# sourced for this; the image is pinned by digest, so its functions do not change underneath.
set -Eeo pipefail
# shellcheck source=/dev/null
source /usr/local/bin/docker-entrypoint.sh
docker_setup_env
docker_create_db_directories
if [ -z "$DATABASE_ALREADY_EXISTS" ]; then
  docker_verify_minimum_env
  docker_error_old_databases
  ls /docker-entrypoint-initdb.d/ > /dev/null
  docker_init_database_dir
  pg_setup_hba_conf postgres
  export PGPASSWORD="${PGPASSWORD:-$POSTGRES_PASSWORD}"
  docker_temp_server_start postgres "$@"
  docker_setup_db
  docker_process_init_files /docker-entrypoint-initdb.d/*
  docker_temp_server_stop
  unset PGPASSWORD
  echo "postgres: new volume initialised, before archiving starts"
fi
