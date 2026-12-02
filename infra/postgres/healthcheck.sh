#!/bin/sh
# The database's healthcheck (ADR 0048): healthy once roles.sh has run and the server takes connections.
# pg_isready runs by exec, as the shell's last act: a healthcheck that times out is killed, and a child it left
# behind would be reaped by whoever is PID 1 (compose's init: true makes that Docker's init, not the postmaster).
set -eu
[ -f /var/run/postgresql/freightflow-roles-ready ]
exec pg_isready -q -h /var/run/postgresql -U postgres -d "$POSTGRES_DB"
