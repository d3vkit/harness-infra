#!/usr/bin/env ruby
# frozen_string_literal: true

require 'minitest/autorun'
require 'json'
require 'net/http'
require 'uri'
require_relative '../server'

class FakeCollector
  attr_accessor :fail_next, :job_log_response

  def initialize(snapshot)
    @snapshot = snapshot
    @fail_next = false
    @calls = 0
    @job_log_response = {
      'app' => 'kyra', 'job_id' => '123', 'available' => true, 'state' => 'running',
      'source' => 'runner-log', 'content' => "hello log\n", 'bytes' => 10,
      'total_bytes' => 10, 'truncated' => false, 'error' => nil
    }
  end

  def collect
    @calls += 1
    raise 'collector exploded' if @fail_next
    @snapshot
  end

  def job_log(_app, _job_id, _snapshot)
    @job_log_response
  end
end

class FakeActions
  attr_accessor :start_result, :cancel_result
  attr_reader :started_payloads, :cancelled_ids, :details

  def initialize
    @started_payloads = []
    @cancelled_ids = []
    @details = {}
    @start_result = {
      'id' => 1, 'mode' => 'dry-run', 'status' => 'running', 'options' => {},
      'started_at' => '2026-12-26T12:00:00Z', 'finished_at' => nil,
      'exit_code' => nil, 'canceled' => false, 'timed_out' => false,
      'error' => nil, 'output' => '', 'bytes' => 0, 'truncated' => false
    }
    @cancel_result = { ok: true, run: { 'id' => 1, 'status' => 'canceled' } }
  end

  def summary
    { 'script' => 'script/archive_done_linear_tickets.rb', 'running' => false, 'current_run_id' => nil, 'runs' => [] }
  end

  def start(payload)
    @started_payloads << payload
    @start_result
  end

  def run_detail(id)
    @details[id.to_s]
  end

  def cancel(id)
    @cancelled_ids << id.to_s
    @cancel_result
  end
end

class ServerTest < Minitest::Test
  ACTION_HEADERS = {
    'Content-Type' => 'application/json',
    'X-Runner-Dashboard-Action' => '1'
  }.freeze

  def setup
    @snapshot = {
      'generated_at' => '2026-12-26T11:00:00Z',
      'summary' => { 'pairs_total' => 1, 'pairs_running' => 1, 'alerts_critical' => 0, 'alerts_warning' => 0 },
      'alerts' => [],
      'errors' => [],
      'apps' => [{ 'app' => 'kyra', 'pairs' => [] }],
      'unknown_pairs' => []
    }
    @collector = FakeCollector.new(@snapshot)
    @actions = FakeActions.new
    @server = RunnerDashboard::DashboardServer.new(
      collector: @collector,
      actions: @actions,
      port: 0,
      interval: 60,
      logger: nil
    )
    @server.start_background
  end

  def teardown
    @server.stop if @server
  end

  def request(method_klass, path, headers: {}, body: nil)
    uri = URI("http://127.0.0.1:#{@server.port}#{path}")
    http = Net::HTTP.new(uri.host, uri.port)
    http.open_timeout = 5
    http.read_timeout = 5
    req = method_klass.new(uri.request_uri)
    headers.each { |key, value| req[key] = value }
    req.body = body if body
    res = http.request(req)
    {
      status: res.code.to_i,
      headers: res.each_header.each_with_object({}) { |(k, v), h| h[k.downcase] = v },
      body: res.body.to_s
    }
  end

  def get(path)
    request(Net::HTTP::Get, path)
  end

  def test_serves_index_with_csp_and_security_headers
    res = get('/')
    assert_equal 200, res[:status]
    assert_includes res[:headers]['content-type'], 'text/html'
    assert_includes res[:headers]['content-security-policy'], "default-src 'self'"
    assert_equal 'nosniff', res[:headers]['x-content-type-options']
    assert_equal 'no-store', res[:headers]['cache-control']
    assert_includes res[:body], 'CI runner dashboard'
    assert_includes res[:body], '/app.js'
    assert_includes res[:body], '/style.css'
  end

  def test_serves_static_assets
    js = get('/app.js')
    assert_equal 200, js[:status]
    assert_includes js[:headers]['content-type'], 'javascript'
    refute_empty js[:body]

    css = get('/style.css')
    assert_equal 200, css[:status]
    assert_includes css[:headers]['content-type'], 'text/css'
    refute_empty css[:body]
  end

  def test_serves_status_json
    res = get('/api/status')
    assert_equal 200, res[:status]
    assert_includes res[:headers]['content-type'], 'application/json'
    assert_equal @snapshot, JSON.parse(res[:body])
  end

  def test_healthz
    res = get('/healthz')
    assert_equal 200, res[:status]
    assert_equal({ 'ok' => true }, JSON.parse(res[:body]))
  end

  def test_unknown_route_and_static_traversal_return_404
    assert_equal 404, get('/nope')[:status]
    assert_equal 404, get('/../collector.rb')[:status]
    assert_equal 404, get('/public/index.html')[:status]
  end

  def test_non_get_methods_rejected_with_405
    res = request(Net::HTTP::Post, '/api/status')
    assert_equal 405, res[:status]
    assert_equal 'GET, HEAD', res[:headers]['allow']
  end

  def test_head_returns_headers_without_body
    res = request(Net::HTTP::Head, '/')
    assert_equal 200, res[:status]
    assert_empty res[:body]
    assert_operator res[:headers]['content-length'].to_i, :>, 0
  end

  def test_collection_failure_marks_snapshot_stale_and_keeps_previous_data
    @collector.fail_next = true
    @server.refresh!
    data = JSON.parse(get('/api/status')[:body])
    assert_equal true, data['stale']
    assert_includes data['last_error'], 'collector exploded'
    assert_equal 1, data['apps'].length
    assert_equal 'kyra', data['apps'].first['app']
    assert(data['errors'].any? { |e| e['source'] == 'collector' })
  end

  def test_serves_job_log_json
    res = get('/api/jobs/kyra/123/log')
    assert_equal 200, res[:status]
    assert_includes res[:headers]['content-type'], 'application/json'
    data = JSON.parse(res[:body])
    assert_equal true, data['available']
    assert_equal 'hello log', data['content'].strip
  end

  def test_invalid_job_log_paths_return_404
    assert_equal 404, get('/api/jobs/kyra/not-a-number/log')[:status]
    assert_equal 404, get('/api/jobs/kyra/123/other')[:status]
    assert_equal 404, get('/api/jobs/../123/log')[:status]
  end

  def test_serves_archive_action_summary
    res = get('/api/actions/archive')
    assert_equal 200, res[:status]
    data = JSON.parse(res[:body])
    assert_equal true, data['actions_enabled']
    assert_equal 'script/archive_done_linear_tickets.rb', data['script']
    assert_equal false, data['running']
  end

  def test_archive_run_post_requires_action_headers_and_json
    post = Net::HTTP::Post
    res = request(post, '/api/actions/archive/runs', headers: { 'Content-Type' => 'application/json' }, body: '{}')
    assert_equal 403, res[:status]

    res = request(post, '/api/actions/archive/runs',
                  headers: { 'Content-Type' => 'text/plain', 'X-Runner-Dashboard-Action' => '1' }, body: '{}')
    assert_equal 415, res[:status]

    res = request(post, '/api/actions/archive/runs', headers: ACTION_HEADERS, body: '{bad json')
    assert_equal 400, res[:status]

    res = request(post, '/api/actions/archive/runs', headers: ACTION_HEADERS, body: JSON.generate('dry_run' => true))
    assert_equal 200, res[:status]
    assert_equal 'running', JSON.parse(res[:body])['status']
    assert_equal 1, @actions.started_payloads.length
    assert_equal true, @actions.started_payloads.first['dry_run']
  end

  def test_archive_run_validation_errors_pass_through
    @actions.start_result = { ok: false, error: 'confirm=true is required', status: 400 }
    res = request(Net::HTTP::Post, '/api/actions/archive/runs', headers: ACTION_HEADERS,
                  body: JSON.generate('dry_run' => false, 'confirm' => false))
    assert_equal 400, res[:status]
    assert_includes JSON.parse(res[:body])['error'], 'confirm=true'
  end

  def test_archive_run_detail_and_404
    @actions.details['5'] = { 'id' => 5, 'status' => 'succeeded', 'output' => 'ok' }
    res = get('/api/actions/archive/runs/5')
    assert_equal 200, res[:status]
    assert_equal 'succeeded', JSON.parse(res[:body])['status']
    assert_equal 404, get('/api/actions/archive/runs/999')[:status]
  end

  def test_archive_cancel_requires_post_and_headers
    res = get('/api/actions/archive/runs/5/cancel')
    assert_equal 405, res[:status]

    res = request(Net::HTTP::Post, '/api/actions/archive/runs/5/cancel', headers: { 'Content-Type' => 'application/json' }, body: '{}')
    assert_equal 403, res[:status]

    res = request(Net::HTTP::Post, '/api/actions/archive/runs/5/cancel', headers: ACTION_HEADERS, body: '{}')
    assert_equal 200, res[:status]
    assert_equal ['5'], @actions.cancelled_ids
  end

  def test_archive_actions_reject_cross_origin
    headers = ACTION_HEADERS.merge('Origin' => 'https://evil.example')
    res = request(Net::HTTP::Post, '/api/actions/archive/runs', headers: headers, body: '{}')
    assert_equal 403, res[:status]
    assert_equal 0, @actions.started_payloads.length
  end

  def test_non_loopback_host_disables_actions
    server = RunnerDashboard::DashboardServer.new(
      collector: @collector, actions: @actions, host: '0.0.0.0', port: 0, logger: nil
    )
    assert_equal false, server.send(:loopback_host?)
  end

  def test_cli_parse_options_defaults_and_overrides
    defaults = RunnerDashboard::CLI.parse_options([])
    assert_equal '127.0.0.1', defaults[:host]
    assert_equal 8787, defaults[:port]
    assert_equal 15, defaults[:interval]
    assert_equal false, defaults[:once]

    custom = RunnerDashboard::CLI.parse_options(%w[--host 0.0.0.0 --port 9000 --interval 30 --once])
    assert_equal '0.0.0.0', custom[:host]
    assert_equal 9000, custom[:port]
    assert_equal 30, custom[:interval]
    assert_equal true, custom[:once]
  end
end
