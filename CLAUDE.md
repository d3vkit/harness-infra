@AGENTS.md

# CLAUDE.md

## Critical Rules (always active)

- **Harness MCP is canonical** — query the `harness` MCP before coding; rebuild this repo's tier with `source script/lib/harness_env.sh && ruby script/build_harness_db.rb` after changing `docs/harness/harness-infra-rules.md`.
- **Global tiers have one writer** — edit `rules/global-*.md` / `rules/global-invariants.json` and run `ruby script/build_global_rules.rb`; never seed a `global*` tier from `script/build_harness_db.rb`.
- **Every check must be able to fail** — no green-without-asserting CI steps; include a negative self-test for any checker.
- **Ruby 2.6 floor** — `script/*.rb` and dashboard code must stay parseable by the host's system Ruby 2.6.
- **No secrets in dashboard output or on the runner VM** — actions require loopback + same-origin + `X-Runner-Dashboard-Action: 1`.

## Context Rules

The SessionStart hook prints critical universal rules from the harness DB (global + global-infra + harness-infra tiers). Query the `harness` MCP for full rules; the static tier sources are `docs/harness/harness-infra-rules.md` and `rules/global-*.md`.
