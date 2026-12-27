# AGENTS.md

Canonical agent runbook for **harness-infra** — the shared infrastructure repo that owns the
agent-governance Postgres (`agent_harness` schema), the canonical global rule tiers, the
self-hosted CI runner infra + dashboard, the adversarial-review engine, and the shared rubocop
cops.

**Primary source for rules, contracts, and role guidance:** Query the `harness` MCP server
(`agent_harness` Postgres schema). Fall back to `docs/harness/harness-infra-rules.md` and
`docs/runbooks/` only if the harness MCP is unavailable.

harness-infra is both the owner of the shared `global*` rule tiers and an app-tier participant
(`app='harness-infra'`, stack `infra`).

---

## Authoritative Runtime

- Work runs on the host (this repo has no devcontainer). Scripts that touch the DB source
  `script/lib/harness_env.sh`, which points at `127.0.0.1:55432` on the host and
  `harness-db:5432` inside a container on `agent-harness-net`.
- Self-hosted CI runners are managed with `ci-runner/bin/ci-runner`; the local status dashboard
  is `ci-runner/bin/runner-dashboard` (or the LaunchAgent on `127.0.0.1:8787`).

## Harness Rules

- The `harness` MCP is canonical; query it before coding and after rule changes.
- Edit this repo's app-tier rules in `docs/harness/harness-infra-rules.md`, then rebuild:
  `source script/lib/harness_env.sh && ruby script/build_harness_db.rb`.
- Edit universal/stack rules in `rules/global-*.md` or `rules/global-invariants.json`, then run
  `ruby script/build_global_rules.rb` — the sole writer of the `global*` tiers.

## Key Commands

- `ruby script/verify_global_rules.rb` — rule-source checks (no DB); `--round-trip` only against a throwaway DB.
- `script/check_harness_contract.sh .` — static read-path contract check.
- `script/verify_harness_readers.sh` — live all-tiers check across sibling participant checkouts.
- `script/check_ruby26_syntax.sh` — Ruby 2.6 syntax floor for `script/*.rb`.
- `ruby ci-runner/dashboard/test/collector_test.rb`, `actions_test.rb`, `server_test.rb` — dashboard tests.
- `ruby ci-review/test/run_review_test.rb` — adversarial-review engine tests.
- `cd rubocop-harness && bundle exec rspec` — shared cop specs.
- `cd ci-runner && bin/runner-dashboard` — local runner status dashboard (`--once` for one JSON snapshot).

## Working Agreements

- Linear is the canonical task tracker; link work to a ticket and use a dedicated worktree
  (`git worktree add -b <branch> .worktrees/<ticket-id> HEAD`), matching the global rules.
- Every CI check must be able to fail; pair checkers with negative self-tests.
- Never put secrets on the self-hosted runner VM or in dashboard output.
- Follow the comment policy and repo conventions in the loaded harness rules.

## Reference

- `README.md` — harness DB, rule tiers, onboarding pointer.
- `docs/runbooks/new-harness-integration.md` — onboarding a new app or stack.
- `docs/runbooks/self-hosted-ci-runner.md` and `ci-runner/README.md` — runner infra.
- `docs/runbooks/ci-adversarial-review.md` and `ci-review/prompt.md` — review gate.
