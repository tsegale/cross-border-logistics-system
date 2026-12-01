#!/bin/sh
# The database container's healthcheck: healthy only once the server takes connections and start.sh has set up its
# roles (roles.sh, ADR 0048). Its dependants wait for healthy, so nothing connects before the owner and the runtime
# role are as ADR 0048 says, and a database still recovering from a restore stays unhealthy.
set -eu
pg_isready -q -h /var/run/postgresql -U postgres -d "$POSTGRES_DB"
[ -f /var/run/postgresql/freightflow-roles-ready ]
