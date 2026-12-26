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

class ServerTest < Minitest::Test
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
    @server = RunnerDashboard::DashboardServer.new(
      collector: @collector,
      port: 0,
      interval: 60,
      logger: nil
    )
    @server.start_background
  end

  def teardown
    @server.stop if @server
  end

  def request(method_klass, path)
    uri = URI("http://127.0.0.1:#{@server.port}#{path}")
    http = Net::HTTP.new(uri.host, uri.port)
    http.open_timeout = 5
    http.read_timeout = 5
    req = method_klass.new(uri.request_uri)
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
