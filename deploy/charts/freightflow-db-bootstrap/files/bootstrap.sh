#!/bin/sh
# One RDS database's owner role (ADR 0048, ADR 0051), as infra/postgres/roles.sh makes it on compose and kind: the
# owner logs in, owns the database and its public schema, and runs the migrations; it is never a superuser (RDS has
# none to give). With FREIGHTFLOW_DB_OWNER_MANAGES_ROLES it may create the runtime and monitoring roles and set their
# passwords (CREATEROLE, and pg_monitor to hand on), as the services' migrations and afterMigrate.sql do. Idempotent:
# it runs before every sync, and puts back a role an operator changed by hand.
#
# Runs as RDS's master user, whose login RDS keeps in Secrets Manager and rotates; nothing else uses that login.
#
# Environment: PGHOST, PGDATABASE, FREIGHTFLOW_DB_OWNER, FREIGHTFLOW_DB_OWNER_MANAGES_ROLES (true|false),
# PGSSLMODE=verify-full and PGSSLROOTCERT (RDS's regional roots). Files: /run/secrets/master_username,
# /run/secrets/master_password, /run/secrets/owner_password.
set -eu

OWNER="${FREIGHTFLOW_DB_OWNER:?FREIGHTFLOW_DB_OWNER is not set}"
MANAGES_ROLES="${FREIGHTFLOW_DB_OWNER_MANAGES_ROLES:-false}"
[ -s /run/secrets/owner_password ] || { echo "bootstrap: the owner's password is missing"; exit 1; }

PGUSER="$(cat /run/secrets/master_username)"
# In this process's environment only, for libpq: never in an argument a process list shows.
PGPASSWORD="$(cat /run/secrets/master_password)"
export PGUSER PGPASSWORD

exec psql -v ON_ERROR_STOP=1 -qtAX -v owner="$OWNER" -v db="$PGDATABASE" -v manages_roles="$MANAGES_ROLES" \
  -v password_file=/run/secrets/owner_password <<'SQL'
-- Read by psql itself, so the owner's password is in no process's arguments either.
\set password `cat :'password_file'`
SELECT NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'owner') AS create_owner \gset
\if :create_owner
CREATE ROLE :"owner" LOGIN;
\endif
-- SUPERUSER, REPLICATION and BYPASSRLS are left unstated: only a superuser may name them, and RDS's master user is not
-- one, so it cannot have given them either.
ALTER ROLE :"owner" WITH LOGIN NOCREATEDB INHERIT PASSWORD :'password';
\if :manages_roles
-- PostgreSQL 16 and later: CREATEROLE manages only the roles it created or holds ADMIN on, and grants a predefined
-- role only with ADMIN on it. INHERIT FALSE and SET FALSE: the owner may hand pg_monitor on, not use it.
ALTER ROLE :"owner" CREATEROLE;
GRANT pg_monitor TO :"owner" WITH ADMIN TRUE, INHERIT FALSE, SET FALSE;
\else
ALTER ROLE :"owner" NOCREATEROLE;
\endif
-- The master user created the owner, so it holds ADMIN on it; giving a database away also needs SET on the new owner.
GRANT :"owner" TO CURRENT_USER WITH INHERIT FALSE, SET TRUE;
-- The public schema belongs to pg_database_owner (PostgreSQL 15 and later), so the owner has it too, and nobody else
-- may create in it.
ALTER DATABASE :"db" OWNER TO :"owner";
SELECT format('bootstrap: %s owns %s', :'owner', :'db');
SQL
