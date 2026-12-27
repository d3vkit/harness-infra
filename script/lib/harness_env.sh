#!/usr/bin/env bash
# harness_env.sh — context-aware connection env for the shared harness Postgres.
#
# Source this file in any harness script or hook:
#   source "$(dirname "$0")/../lib/harness_env.sh"   # from script/
#   source "$PROJECT_DIR/script/lib/harness_env.sh"  # from hooks
#
# Inside a devcontainer on agent-harness-net the DB is at harness-db:5432.
# On the host (or a container not on the network) it is at 127.0.0.1:55432.
# Safe to source repeatedly — guarded by HARNESS_ENV_LOADED. The guard also
# verifies PGHOST is actually exported: an inherited HARNESS_ENV_LOADED=1 from a
# parent shell that did not pass PGHOST through must NOT short-circuit before the
# connection vars are set, or callers under `set -u` fail with
# "PGHOST: unbound variable".
[ "${HARNESS_ENV_LOADED:-}" = "1" ] && [ -n "${PGHOST:-}" ] && return 0

if [ -f /.dockerenv ]; then
  export PGHOST=harness-db
  export PGPORT=5432
else
  export PGHOST=127.0.0.1
  export PGPORT=55432
fi

export PGDATABASE=postgres
export PGUSER=postgres
export PGPASSWORD=postgres

# App-scoped participant. 'global' is the reserved shared tier and must never be
# seeded from here.
export HARNESS_APP="${HARNESS_APP:-harness-infra}"

# HARNESS_STACK selects the stack-specific global tier (global-<stack>) loaded
# alongside the common 'global' tier. harness-infra is infrastructure tooling.
export HARNESS_STACK="${HARNESS_STACK:-infra}"

# libpq is keg-only on a brew host (not symlinked into PATH); make psql reachable.
if ! command -v psql >/dev/null 2>&1 && [ -d /opt/homebrew/opt/libpq/bin ]; then
  export PATH="/opt/homebrew/opt/libpq/bin:$PATH"
fi

HARNESS_ENV_LOADED=1
export HARNESS_ENV_LOADED
