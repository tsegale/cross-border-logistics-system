#!/bin/sh
# The database's roles (ADR 0048), run by start.sh as the superuser over the container's own socket, on every start,
# before the healthcheck passes. Idempotent.
#
#   postgres     the image's superuser: this container's own init, pgBackRest and operators' psql over the socket.
#                No password anyone knows, and pg_hba.conf refuses it over TCP.
#   <owner>      FREIGHTFLOW_DB_OWNER: owns the database and its schema, runs the migrations (the service's migrate
#                container), never a superuser. With FREIGHTFLOW_DB_OWNER_MANAGES_ROLES it may create the runtime and
#                monitoring roles and set their passwords (CREATEROLE, and pg_monitor to hand on), as V13, V18 and V5
#                and afterMigrate.sql do.
#
# A volume from before ADR 0048 has the owner as its bootstrap superuser (the image made POSTGRES_USER one, and the
# bootstrap superuser can never lose the attribute). It is converted in place: the bootstrap superuser is renamed
# postgres, a new owner role takes its name and everything it owned in the schema, and the default privileges it set
# are set again for the new owner.
#
# Environment: POSTGRES_DB, FREIGHTFLOW_DB_OWNER, FREIGHTFLOW_DB_OWNER_PASSWORD_FILE,
# FREIGHTFLOW_DB_OWNER_MANAGES_ROLES (true|false), FREIGHTFLOW_DB_OWNER_REPLICATION (true|false, the CDC benchmark).
set -eu

DB="${POSTGRES_DB:?POSTGRES_DB is not set}"
OWNER="${FREIGHTFLOW_DB_OWNER:?FREIGHTFLOW_DB_OWNER is not set}"
PASSWORD_FILE="${FREIGHTFLOW_DB_OWNER_PASSWORD_FILE:?FREIGHTFLOW_DB_OWNER_PASSWORD_FILE is not set}"
MANAGES_ROLES="${FREIGHTFLOW_DB_OWNER_MANAGES_ROLES:-false}"
REPLICATION="${FREIGHTFLOW_DB_OWNER_REPLICATION:-false}"
SOCKET="${FREIGHTFLOW_DB_SOCKET:-/var/run/postgresql}"
SETUP=freightflow_setup

[ "$OWNER" != postgres ] || { echo "roles: the owner may not be the superuser postgres"; exit 1; }
[ -s "$PASSWORD_FILE" ] || { echo "roles: $PASSWORD_FILE is missing or empty"; exit 1; }

sql() {
  login="$1"
  shift
  psql -h "$SOCKET" -U "$login" -d "$DB" -v ON_ERROR_STOP=1 -qtAX "$@"
}

bootstrap_name() {
  sql "$1" -c "SELECT rolname FROM pg_roles WHERE oid = 10" 2> /dev/null
}

# The bootstrap superuser's name: postgres, or the owner's on a volume from before ADR 0048.
if bootstrap="$(bootstrap_name postgres)"; then :
elif bootstrap="$(bootstrap_name "$OWNER")"; then :
elif bootstrap="$(bootstrap_name "$SETUP")"; then :
else
  echo "roles: cannot log in over the socket as postgres, $OWNER or $SETUP"
  exit 1
fi

if [ "$bootstrap" = "$OWNER" ]; then
  # A session cannot rename its own user: a second superuser renames the bootstrap one, then is dropped below.
  sql "$OWNER" -c "SELECT 1 FROM pg_roles WHERE rolname = '$SETUP'" | grep -q 1 \
    || sql "$OWNER" -c "CREATE ROLE $SETUP SUPERUSER LOGIN"
  sql "$SETUP" -v owner="$OWNER" <<'SQL'
ALTER ROLE :"owner" RENAME TO postgres;
ALTER ROLE postgres PASSWORD NULL;
SQL
  echo "roles: $DB's bootstrap superuser $OWNER renamed postgres; $OWNER becomes an owner without superuser"
elif [ "$bootstrap" != postgres ]; then
  echo "roles: the bootstrap superuser is $bootstrap, expected postgres or $OWNER"
  exit 1
fi

sql postgres -v db="$DB" -v owner="$OWNER" -v password_file="$PASSWORD_FILE" \
  -v manages_roles="$MANAGES_ROLES" -v replication="$REPLICATION" -v setup="$SETUP" <<'SQL'
-- Read by psql itself, so the password is in no process's arguments.
\set password `cat :'password_file'`
SELECT NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'owner') AS create_owner \gset
\if :create_owner
CREATE ROLE :"owner" LOGIN;
\endif
-- Every attribute stated, so a role an operator changed by hand is put back.
ALTER ROLE :"owner" WITH LOGIN NOSUPERUSER NOCREATEDB NOBYPASSRLS INHERIT PASSWORD :'password';
\if :replication
ALTER ROLE :"owner" REPLICATION;
\else
ALTER ROLE :"owner" NOREPLICATION;
\endif
\if :manages_roles
-- PostgreSQL 16 and later: CREATEROLE manages only the roles it created or holds ADMIN on, and grants a predefined
-- role only with ADMIN on it. INHERIT FALSE and SET FALSE: the owner may hand pg_monitor on, not use it.
ALTER ROLE :"owner" CREATEROLE;
GRANT pg_monitor TO :"owner" WITH ADMIN TRUE, INHERIT FALSE, SET FALSE;
\else
ALTER ROLE :"owner" NOCREATEROLE;
\endif
ALTER DATABASE :"db" OWNER TO :"owner";

-- What the bootstrap superuser still owns in the schema (a converted volume) becomes the owner's. A sequence that
-- belongs to a column follows its table; so do indexes, and each table's row type.
SELECT format('ALTER %s %s OWNER TO %I',
              CASE c.relkind WHEN 'v' THEN 'VIEW' WHEN 'm' THEN 'MATERIALIZED VIEW' WHEN 'S' THEN 'SEQUENCE'
                             WHEN 'f' THEN 'FOREIGN TABLE' ELSE 'TABLE' END,
              c.oid::regclass, :'owner')
  FROM pg_class c
 WHERE c.relnamespace = 'public'::regnamespace AND c.relowner = 10 AND c.relkind IN ('r', 'p', 'v', 'm', 'f', 'S')
   AND NOT (c.relkind = 'S' AND EXISTS (SELECT 1 FROM pg_depend d
                                         WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid
                                           AND d.deptype IN ('a', 'i')))
\gexec
SELECT format('ALTER %s %s OWNER TO %I', CASE p.prokind WHEN 'a' THEN 'AGGREGATE' ELSE 'ROUTINE' END,
              p.oid::regprocedure, :'owner')
  FROM pg_proc p
 WHERE p.pronamespace = 'public'::regnamespace AND p.proowner = 10
\gexec
SELECT format('ALTER %s %s OWNER TO %I', CASE t.typtype WHEN 'd' THEN 'DOMAIN' ELSE 'TYPE' END,
              t.oid::regtype, :'owner')
  FROM pg_type t
 WHERE t.typnamespace = 'public'::regnamespace AND t.typowner = 10
   AND (t.typtype IN ('e', 'r', 'd')
        OR (t.typtype = 'c' AND (SELECT relkind FROM pg_class WHERE oid = t.typrelid) = 'c'))
\gexec

-- Default privileges belong to the role that creates the objects: what the bootstrap superuser set (V13, V18, V5 on
-- a converted volume) is set again for the owner, which creates every later table.
SELECT format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA public GRANT %s ON %s TO %I', :'owner',
              string_agg(DISTINCT a.privilege_type, ', '),
              CASE d.defaclobjtype WHEN 'r' THEN 'TABLES' WHEN 'S' THEN 'SEQUENCES' WHEN 'f' THEN 'FUNCTIONS'
                                   WHEN 'T' THEN 'TYPES' END,
              g.rolname)
  FROM pg_default_acl d
 CROSS JOIN LATERAL aclexplode(d.defaclacl) a
  JOIN pg_roles g ON g.oid = a.grantee
 WHERE d.defaclrole = 10 AND d.defaclnamespace = 'public'::regnamespace AND a.grantee <> 10
   AND d.defaclobjtype IN ('r', 'S', 'f', 'T')
 GROUP BY d.defaclobjtype, g.rolname
\gexec

\if :manages_roles
-- The runtime and monitoring roles a converted volume's bootstrap superuser created: the owner sets their passwords
-- (afterMigrate.sql), which needs ADMIN on them, and nothing more.
SELECT format('GRANT %I TO %I WITH ADMIN TRUE, INHERIT FALSE, SET FALSE', r.rolname, :'owner')
  FROM pg_roles r
 WHERE r.oid <> 10 AND NOT r.rolsuper AND r.rolname !~ '^pg_' AND r.rolname NOT IN (:'owner', :'setup')
   AND NOT EXISTS (SELECT 1 FROM pg_auth_members m
                    WHERE m.roleid = r.oid AND m.member = (SELECT oid FROM pg_roles WHERE rolname = :'owner')
                      AND m.admin_option)
\gexec
\endif

DROP ROLE IF EXISTS :"setup";
SQL
