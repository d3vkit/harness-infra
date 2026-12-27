# Harness-infra harness rules

Source of truth for harness-infra's **app-scoped** tier (`app='harness-infra'`) in the shared
agent-governance Postgres. `script/build_harness_db.rb` parses this file into
`agent_harness.rules`. Each `## Heading` is a category; each bullet is one rule. Severity is
inferred (never/must/always/do-not → critical). Seeds only the `harness-infra` tier; never the
shared `global*` tiers — those are owned centrally by `script/build_global_rules.rb`.

harness-infra is the shared infrastructure repo: the agent-governance Postgres, the canonical
global rule tiers, the self-hosted GitHub Actions runner infra + dashboard, the adversarial
review engine, and the shared rubocop cops.

## Toolchain

- Scripts under `script/` and `ci-runner/dashboard/` must parse on Ruby 2.6 (macOS system `/usr/bin/ruby`); never use Ruby 3.1 shorthand hashes or newer syntax — `script/check_ruby26_syntax.sh` enforces the floor for `script/*.rb`.
- `ci-runner/dashboard` must use only the Ruby standard library (no gems) so the dashboard starts under the host's system Ruby.
- Query the shared harness Postgres with Ruby (`pg` gem), `script/lib/harness_env.sh`, or `docker exec -e PGPASSWORD=postgres agent-harness-infra-harness-db-1 psql -U postgres -d postgres -c ...`; the harness MCP `query_database` is read-only and must never be used for writes.

## Workflow

- The `global`, `global-rails`, `global-expo`, `global-godot`, `global-unreal`, and `global-infra` tiers and the shared `app='global'` invariants are owned solely by `script/build_global_rules.rb`; to change them edit `rules/global-*.md` or `rules/global-invariants.json` and re-run that seeder.
- `script/build_harness_db.rb` seeds only `app='harness-infra'` rows and must abort if `HARNESS_APP` starts with `global`; never introduce an unscoped DELETE or reference a `global*` tier from it.
- Every CI check must be able to fail — never add a check that reports green without asserting something, and pair each checker with a negative self-test against a defective fixture (VEN-1310/VEN-1392).
- When adding a stack or participant, update `TIERS` in `script/build_global_rules.rb`, the tier table in `README.md`, the participant list in `docs/runbooks/new-harness-integration.md`, and `PARTICIPANTS` in `script/verify_harness_readers.sh` together.
- Run `ruby script/verify_global_rules.rb` after editing rule sources; only run its `--round-trip` against a throwaway database, never the shared harness DB.
- Run `script/check_harness_contract.sh .` and `script/verify_harness_readers.sh` after any harness read-path or tier change.

## Architecture

- `db/harness_schema.sql` is the canonical schema; regenerate it via `pg_dump` piped through `script/clean_schema_dump.rb` and verify it applies through the `pg` gem, not only `psql`.
- The runner dashboard binds `127.0.0.1` by default and must never put PATs, `LINEAR_API_KEY`, or other secrets in its HTML or JSON.
- Dashboard maintenance actions are disabled unless the server binds loopback and receives a same-origin JSON `POST` with the `X-Runner-Dashboard-Action: 1` header; run scripts through validated argv with no shell interpolation.
- Dashboard runner actions (`bin/ci-runner <app> reset|up|down`) must require `confirm=true`, validate the app against `ci-runner/apps/<app>.env`, accept `replicas` 1–20 for reset/up, run one action per app at a time, and refuse `reset`/`down` while any pair is busy unless `force=true`.
- A self-hosted CI job is root on this Mac's Docker VM by design; never place `ANTHROPIC_API_KEY` or any cross-app secret on that VM — the adversarial review gate runs on GitHub-hosted runners.

## Testing

- Run the dashboard unit tests before finishing dashboard changes: `ruby ci-runner/dashboard/test/collector_test.rb`, `ruby ci-runner/dashboard/test/actions_test.rb`, and `ruby ci-runner/dashboard/test/server_test.rb` (pure Ruby stdlib/minitest; no Docker or GitHub needed).
- Run `ruby ci-review/test/run_review_test.rb` and the `rubocop-harness` specs (`cd rubocop-harness && bundle exec rspec`) after changes to those components.
