#!/usr/bin/env ruby
# frozen_string_literal: true

# build_harness_db.rb — seed harness-infra's app-scoped tier in the shared
# agent-governance Postgres.
#
# App-scoped ONLY: it reads, deletes, and writes only rows WHERE app=HARNESS_APP.
# It NEVER touches any shared global* tier (owned centrally by
# script/build_global_rules.rb); rewriting one from here would corrupt the rules
# for every participating app.
#
# Usage:
#   source script/lib/harness_env.sh     # sets PG* + HARNESS_APP=harness-infra
#   ruby script/build_harness_db.rb
#
# Idempotent: re-running replaces this app's rules with the current contents of
# docs/harness/harness-infra-rules.md.

require "pg"
require "pathname"

Encoding.default_external = Encoding::UTF_8
Encoding.default_internal = Encoding::UTF_8

ROOT        = Pathname.new(__dir__).join("..").realpath
HARNESS_APP = ENV.fetch("HARNESS_APP", "harness-infra").freeze
RULES_DOC   = ROOT.join("docs/harness/#{HARNESS_APP}-rules.md")

abort "refusing to run: HARNESS_APP must not start with 'global' (got #{HARNESS_APP})" if HARNESS_APP.start_with?("global")

DB = {
  host: ENV.fetch("PGHOST", "127.0.0.1"),
  port: Integer(ENV.fetch("PGPORT", "55432")),
  dbname: ENV.fetch("PGDATABASE", "postgres"),
  user: ENV.fetch("PGUSER", "postgres"),
  password: ENV.fetch("PGPASSWORD", "postgres")
}.freeze

def infer_severity(text)
  down = text.downcase
  return "critical" if down.match?(/\bnever\b|\bmust\b|\balways\b|non.negotiable|do not\b|before writing/)
  return "advisory" if down.match?(/\bconsider\b|\bmay\b|\bmight\b|\bprefer\b|suggest/)
  "standard"
end

CATEGORY_MAP = {
  "toolchain"    => "toolchain",
  "workflow"     => "workflow",
  "architecture" => "architecture",
  "testing"      => "testing",
  "data"         => "data_model",
  "security"     => "security"
}.freeze

def map_category(heading)
  key = heading.to_s.downcase
  CATEGORY_MAP.each { |match, cat| return cat if key.include?(match) }
  "workflow"
end

def collect_rules
  abort "rules source not found: #{RULES_DOC}" unless RULES_DOC.exist?

  rules = []
  heading = nil

  File.read(RULES_DOC).each_line do |line|
    if line.match?(/^## /)
      heading = line.sub(/^## /, "").strip
      next
    end
    next unless heading

    m = line.match(/^\s*(?:[-*]|\d+\.)\s+(.+)/)
    next unless m

    text = m[1].strip
    next if text.empty?

    rules << {
      app: HARNESS_APP,
      role: "universal",
      category: map_category(heading),
      severity: infer_severity(text),
      rule_text: text,
      source_file: "docs/harness/harness-infra-rules.md",
      source_heading: heading
    }
  end

  rules
end

def rebuild!
  puts "build_harness_db: HARNESS_APP=#{HARNESS_APP} target=#{DB[:host]}:#{DB[:port]}"
  rules = collect_rules
  conn = PG.connect(DB)

  # App-scoped delete + insert. Never references any global* tier or another app.
  conn.exec_params("DELETE FROM agent_harness.rules WHERE app = $1", [HARNESS_APP])

  rules.each do |r|
    conn.exec_params(
      "INSERT INTO agent_harness.rules (app, role, category, severity, rule_text, source_file, source_heading) " \
      "VALUES ($1,$2,$3,$4,$5,$6,$7)",
      [r[:app], r[:role], r[:category], r[:severity], r[:rule_text], r[:source_file], r[:source_heading]]
    )
  end

  app_count    = conn.exec_params("SELECT COUNT(*) FROM agent_harness.rules WHERE app = $1", [HARNESS_APP])[0]["count"]
  global_count = conn.exec("SELECT COUNT(*) FROM agent_harness.rules WHERE app = 'global'")[0]["count"]
  puts "rules: seeded #{app_count} app='#{HARNESS_APP}' rules (shared global tier untouched: #{global_count})"

  conn.close
end

rebuild! if __FILE__ == $PROGRAM_NAME
