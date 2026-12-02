# 48. Migrations apart from the services, and an owner that is no superuser

Date: 2026-12-01 · Status: Accepted · Amends ADR 0041 (database roles) · Builds on ADR 0019 (secrets), ADR 0046 (backups)

## Context
ADR 0041 gave every database an owner, a runtime role and a monitoring role, and left one gap in its consequences:
Flyway ran inside each service at start, as the owner, so every service container mounted the owner's password and
kept it for its whole life. Worse, the owner was the role the Postgres image creates from `POSTGRES_USER`, which the
image makes a superuser: a compromised service could log in as a superuser, drop the ledger's triggers (or set
`session_replication_role = replica`, which skips them) and rewrite history, the exact thing the roles exist to stop.

## Sources, checked 2026-12-01
- PostgreSQL 17: `CREATE ROLE` and `GRANT` (since 16, `CREATEROLE` manages only roles the creator holds `ADMIN` on, a
  role created by a `CREATEROLE` role is granted to its creator `WITH ADMIN`, and granting a predefined role such as
  `pg_monitor` needs `ADMIN` on it); `ALTER ROLE ... RENAME` (not the session's own user); the bootstrap superuser
  (OID 10) cannot lose `SUPERUSER`; `REASSIGN OWNED` refuses objects owned by it; `session_replication_role` is
  superuser-only; `ALTER TABLE ... DISABLE TRIGGER` and `DROP TRIGGER` need ownership.
- The `postgres` image's entrypoint: `POSTGRES_USER` becomes the bootstrap superuser; it refuses to initialise without
  `POSTGRES_PASSWORD` unless host authentication is `trust`.
- Flyway 12 Java API (`Flyway.configure()...migrate()`, placeholders, `afterMigrate.sql` callbacks).
- Kubernetes Jobs, and Argo CD sync waves and Helm hooks, for running a Job before a rollout (Phase 8, section 2).

## Decision: three roles, and the superuser out of reach
| Role | Who | May |
| --- | --- | --- |
| `postgres` | the database container itself: its init, `roles.sh`, pgBackRest, an operator's `psql` over the socket | everything; no password anyone knows, and `pg_hba.conf` refuses it over TCP |
| owner (`<SERVICE>_DB_USER`) | the migrate container only | owns the database and the schema; `CREATEROLE` and `pg_monitor` `WITH ADMIN, INHERIT FALSE, SET FALSE`, for V13/V18/V5 and `afterMigrate.sql`; no superuser, `CREATEDB`, `REPLICATION` or `BYPASSRLS` |
| `<service>_app`, `monitoring` | the service, the collector | as ADR 0041 |

- **`infra/postgres/roles.sh`** runs as the superuser over the socket on every start of a database container, before
  its healthcheck passes (`healthcheck.sh` waits for its marker): it creates the owner, states every attribute (so a
  role changed by hand is put back), gives it the password from its secret and the database. A new volume's superuser
  gets a random password at init that nobody keeps.
- **Nothing outside the postmaster's own children is reaped by it.** The postmaster takes any child exiting with 2
  or more for a crashed backend and restarts the whole server. As PID 1 it also inherited orphans: a healthcheck that
  timed out under load was killed and left its `pg_isready` (exit 2, no response) behind, and on the laptop all four
  databases went through crash recovery in the same minute, twice (the first time while Keycloak's logins took
  minutes). Compose now runs every database with `init: true`, so Docker's init is PID 1 and reaps such orphans, and
  `healthcheck.sh` ends by `exec`ing `pg_isready`, leaving no child to orphan. The old one-command healthcheck had
  neither problem: `sh -c` runs a single command in its own place.
- **An existing volume is converted in place.** Its owner is the bootstrap superuser, which can never lose the
  attribute, so `roles.sh` has a temporary superuser rename it `postgres`, creates a new owner under the old name, gives
  it everything the bootstrap role owned in the schema (tables, sequences, routines, types), copies the default
  privileges V13, V18 and V5 set (they belong to the role that set them), and grants it `ADMIN` on the roles it must
  set passwords for. `OwnerRoleConversionIntegrationTest` builds such a volume and checks all of it. Backups taken
  before the conversion restore to the old layout and are converted on their first start.
- **Keycloak keeps its owner's password**: it migrates its own schema at start and has no migrate-only mode. Its owner
  is no longer a superuser either. `check_hardening.py` allows it to `keycloak-db` only; Keycloak reads it from
  `keycloak.env`, which Phase 8 moves to the secret store.
- **The CDC benchmark** sets `FREIGHTFLOW_DB_OWNER_REPLICATION`: Debezium reads the write-ahead log as the owner.

## Decision: a migrate mode in each service's image
- **`<image> migrate`** (`DatabaseMigration`, one per service, ADR 0002) applies Flyway's migrations as the owner and
  exits, 0 when the schema is current. No Spring context: it reads the URL, the owner and three passwords from the
  secret files or the environment, refuses a superuser before anything changes, and logs through its own logback
  file. The services depend on `flyway-core` only, not the starter, so they cannot migrate at all.
- **Compose** runs `<service>-migrate` (the service's image, `pull_policy: never`, the owner's, runtime and monitoring
  passwords) once the database is healthy; the service starts after it completed successfully and mounts only its
  runtime role's password. CI's verified images replace both (`verify_images.py`).
- **Kubernetes** (Phase 8, section 2) runs the same command as a Job before each rollout, with the owner's secret
  mounted in the Job only.
- **Tests** set up their container with the same `roles.sh` and migrate with the same `DatabaseMigration`, so there is
  one migration path. Each `DatabaseRolesIntegrationTest` checks the service has no Flyway and that the owner is no
  superuser; banking's checks the runtime role can neither disable, drop nor skip a ledger trigger.
- **`check_hardening.py`** fails CI when a running container holds an owner's password other than its own database.

## Consequences
- A compromised service holds the runtime role's password only: rows, never DDL, never a trigger.
- A compromised migrate container could change the schema, but it runs for seconds with no network listener.
- Running a service from the IDE needs `migrate` first (the same main class with the argument).
- The owner can still disable its own tables' triggers: it owns them, and only the migrate container has its password.
