# Global rules — Infra stack (`global-infra`)

Canonical source for the `app='global-infra'` tier. These universal rules apply to every
infrastructure/tooling participant (currently harness-infra) and are loaded in addition to
the common `global` tier when `HARNESS_STACK=infra`. Seeded only by
`harness-infra/script/build_global_rules.rb`.

## Toolchain

- Host-side maintenance scripts must stay parseable by the macOS system Ruby 2.6 (`/usr/bin/ruby`) and use only the standard library unless a documented dependency (such as the `pg` gem for seeders) is required.
- Read harness connection settings from `script/lib/harness_env.sh`; never hard-code the host or container database address in a script.

## Workflow

- Every check must be able to fail: a check that reports green without asserting something is a bug, and each checker needs a negative case proving it can go red (VEN-1310, VEN-1392).
- External commands are spawned with validated argv arrays and no shell interpolation; bound long-running commands with a timeout and support cancellation.
- Never commit secrets or print them in logs; redact secret values from any streamed output or generated page.

## Architecture

- The MCP `query_database` tool is read-only; all writes go through a seeder or explicit SQL from a host-side script.
- Keep generated or derived views (JSON snapshots, dashboard pages) free of credentials and environment secrets.
