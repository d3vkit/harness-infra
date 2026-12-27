#!/usr/bin/env bash
# SessionStart hook — prints critical universal rules from the harness DB.
# Non-blocking (exit 0 always). Static repo guidance lives in AGENTS.md / CLAUDE.md.
set -euo pipefail

PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"

# Load shared harness connection env (PGHOST/PGPORT/HARNESS_APP/HARNESS_STACK, and
# the libpq PATH fix that makes psql reachable on a brew host).
# shellcheck disable=SC1091
[ -f "$PROJECT_DIR/script/lib/harness_env.sh" ] && . "$PROJECT_DIR/script/lib/harness_env.sh"
export PGPASSWORD

echo "=== Harness DB Context ==="
echo ""

# Critical universal rules — tier order: global, then stack, then this app.
RULES=$(psql -h "${PGHOST:-127.0.0.1}" -p "${PGPORT:-55432}" \
  -U "${PGUSER:-postgres}" -d "${PGDATABASE:-postgres}" \
  -t -A -F '|' \
  -c "SELECT rule_text FROM agent_harness.rules
      WHERE app IN ('global', 'global-${HARNESS_STACK:-infra}', '${HARNESS_APP:-harness-infra}')
        AND role = 'universal' AND severity = 'critical'
      ORDER BY (app = 'global') DESC, (app LIKE 'global-%') DESC, id ASC;" \
  2>/dev/null || true)

if [ -n "$RULES" ]; then
  echo "Universal Rules (critical):"
  echo "$RULES" | while IFS= read -r line; do
    [ -n "$line" ] && echo "  - $line"
  done
  echo ""
fi

if [ -f "$PROJECT_DIR/script/session_context.sh" ]; then
  "$PROJECT_DIR/script/session_context.sh" read 2>/dev/null || true
fi

echo "Query the harness MCP for full rules; static sources: docs/harness/harness-infra-rules.md, rules/global-*.md."
echo "==============================="
