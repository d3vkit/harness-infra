#!/usr/bin/env ruby
# frozen_string_literal: true

require 'minitest/autorun'
require 'json'
require 'tmpdir'
require 'fileutils'
require 'time'
require_relative '../collector'

class FakeRunner
  attr_reader :calls

  def initialize(&block)
    @block = block
    @calls = []
  end

  def call(argv, timeout = 10)
    _ = timeout
    @calls << argv
    @block.call(argv)
  end
end

def ok(out)
  RunnerDashboard::CommandResult.new(out, '', true, nil)
end

def fail_result(message)
  RunnerDashboard::CommandResult.new('', message, false, message)
end

def container_json(options)
  started = (options[:started_at] || Time.utc(2026, 12, 26, 10, 0, 0)).iso8601
  {
    'Id' => options[:id],
    'Name' => "/#{options[:name]}",
    'RestartCount' => options.fetch(:restart_count, 0),
    'Config' => {
      'Image' => options.fetch(:image, 'harness-runner:rails'),
      'Labels' => {
        'com.docker.compose.project' => options[:project],
        'com.docker.compose.service' => options[:service]
      }
    },
    'State' => {
      'Status' => options.fetch(:state, 'running'),
      'Running' => options.fetch(:running, true),
      'Restarting' => options.fetch(:restarting, false),
      'StartedAt' => started,
      'Health' => options[:health] ? { 'Status' => options[:health] } : nil
    },
    'HostConfig' => {
      'NanoCpus' => options.fetch(:nano_cpus, 2_500_000_000),
      'Memory' => options.fetch(:memory, 4 * 1024**3)
    }
  }
end

def stats_json(name, cpu: '0.5%', mem: '100MiB / 4GiB', mem_percent: '2.4%', pids: '20')
  JSON.generate(
    'Name' => name,
    'CPUPerc' => cpu,
    'MemUsage' => mem,
    'MemPerc' => mem_percent,
    'PIDs' => pids
  )
end

class CollectorTest < Minitest::Test
  NOW = Time.utc(2026, 12, 26, 11, 0, 0)

  def setup
    @tmp = Dir.mktmpdir('runner-dashboard-test')
    @apps_dir = File.join(@tmp, 'apps')
    FileUtils.mkdir_p(@apps_dir)
  end

  def teardown
    FileUtils.remove_entry(@tmp)
  end

  def write_app(name, owner: 'd3vkit', repo: nil, stack: 'rails', labels: 'self-hosted,linux,' + name, runner_name: nil, secret: 'ghp_test_secret', autoscale_min: nil, autoscale_max: nil)
    repo ||= name == 'kyra' ? 'kyra_api' : name
    env_text = <<~ENV
      # config for #{name}
      REPO_OWNER=#{owner}
      REPO_NAME=#{repo}        # inline comment
      STACK=#{stack}
      RUNNER_LABELS=#{labels}
      RUNNER_NAME=#{runner_name || "#{name}-mac-runner"}
    ENV
    env_text += "CI_RUNNER_MIN=#{autoscale_min}\n" unless autoscale_min.nil?
    env_text += "CI_RUNNER_MAX=#{autoscale_max}\n" unless autoscale_max.nil?
    File.write(File.join(@apps_dir, "#{name}.env"), env_text)
    return unless secret
    File.write(File.join(@apps_dir, "#{name}.secret.env"), "GITHUB_PAT=#{secret}\n")
  end

  def kyra_containers(project: 'kyra-runner-1', runner_overrides: {}, dind_overrides: {})
    [
      container_json({
        id: 'c-runner', name: "#{project}-runner-1", project: project, service: 'runner'
      }.merge(runner_overrides)),
      container_json({
        id: 'c-dind', name: "#{project}-dind-1", project: project, service: 'dind', health: 'healthy'
      }.merge(dind_overrides))
    ]
  end

  def default_gh_api
    {
      '/repos/d3vkit/kyra_api/actions/runners?per_page=100' => ok(JSON.generate(
        'total_count' => 1,
        'runners' => [{
          'id' => 42,
          'name' => 'kyra-mac-runner-1',
          'status' => 'online',
          'busy' => false,
          'labels' => [{ 'name' => 'self-hosted' }, { 'name' => 'Linux' }, { 'name' => 'kyra' }]
        }]
      )),
      '/repos/d3vkit/kyra_api/actions/runs?per_page=20' => ok(JSON.generate(
        'total_count' => 1,
        'workflow_runs' => [{
          'id' => 100,
          'name' => 'CI',
          'status' => 'completed',
          'conclusion' => 'success',
          'head_branch' => 'main',
          'run_number' => 7,
          'updated_at' => '2026-12-26T10:50:00Z',
          'html_url' => 'https://github.com/d3vkit/kyra_api/actions/runs/100'
        }]
      )),
      '/repos/d3vkit/kyra_api/actions/runs/100/jobs?per_page=100' => ok(JSON.generate(
        'total_count' => 3,
        'jobs' => [
          {
            'id' => 9001, 'name' => 'test', 'status' => 'completed', 'conclusion' => 'success',
            'labels' => ['self-hosted', 'linux', 'kyra'], 'runner_name' => 'kyra-mac-runner-1',
            'started_at' => '2026-12-26T10:40:00Z', 'completed_at' => '2026-12-26T10:45:00Z',
            'html_url' => 'https://github.com/d3vkit/kyra_api/actions/runs/100/job/9001'
          },
          {
            'id' => 9002, 'name' => 'supabase-parity', 'status' => 'completed', 'conclusion' => 'skipped',
            'labels' => ['self-hosted', 'linux', 'kyra'], 'runner_name' => nil,
            'started_at' => nil, 'completed_at' => nil,
            'html_url' => 'https://github.com/d3vkit/kyra_api/actions/runs/100/job/9002'
          },
          {
            'id' => 9003, 'name' => 'auth-e2e', 'status' => 'completed', 'conclusion' => 'success',
            'labels' => ['ubuntu-latest'], 'runner_name' => 'GitHub Actions 100000',
            'started_at' => '2026-12-26T10:40:00Z', 'completed_at' => '2026-12-26T10:44:00Z',
            'html_url' => 'https://github.com/d3vkit/kyra_api/actions/runs/100/job/9003'
          }
        ]
      ))
    }
  end

  def build_runner(containers:, logs: {}, gh_api: nil, stats: [], curl: nil)
    gh_api ||= default_gh_api
    FakeRunner.new do |argv|
      case argv[0]
      when 'docker'
        case argv[1]
        when 'ps'
          ok(containers.map { |c| c['Id'] }.join("\n"))
        when 'inspect'
          ok(JSON.generate(containers))
        when 'exec'
          name = argv[2]
          ok(logs.fetch(name, "WORKER=0\n2026-12-26 10:54:57Z: Listening for Jobs\n"))
        when 'stats'
          ok(stats.join("\n"))
        else
          fail_result("unexpected docker command: #{argv.inspect}")
        end
      when 'gh'
        path = argv[1] == 'api' ? argv[2] : nil
        handler = gh_api[path]
        handler || fail_result("gh: no fixture for #{path}")
      when 'curl'
        if curl
          url = argv.last
          handler = curl[url]
          handler || fail_result('curl: no fixture')
        else
          fail_result('curl: not configured')
        end
      else
        fail_result("unexpected command: #{argv.inspect}")
      end
    end
  end

  def collect(containers:, runner: nil, logs: {}, gh_api: nil, stats: [], curl: nil)
    runner ||= build_runner(containers: containers, logs: logs, gh_api: gh_api, stats: stats, curl: curl)
    collector = RunnerDashboard::Collector.new(
      apps_dir: @apps_dir,
      runner: runner,
      clock: -> { NOW }
    )
    [collector.collect, runner]
  end

  def job_collector(runner)
    RunnerDashboard::Collector.new(
      apps_dir: @apps_dir,
      runner: runner,
      clock: -> { NOW }
    )
  end

  def active_snapshot(job_id: 160, runner_name: 'kyra-mac-runner-1', container: 'kyra-runner-1-runner-1')
    {
      'apps' => [{
        'app' => 'kyra',
        'active_jobs' => [{
          'id' => job_id,
          'name' => 'test',
          'workflow' => 'CI',
          'head_branch' => 'feature',
          'run_number' => 8,
          'runner_name' => runner_name,
          'html_url' => 'https://github.com/d3vkit/kyra_api/actions/runs/101/job/3'
        }],
        'pairs' => [{
          'runner_name' => runner_name,
          'containers' => { 'runner' => { 'name' => container, 'state' => 'running' } },
          'current_job' => { 'id' => job_id }
        }]
      }]
    }
  end

  def test_healthy_idle_pair_snapshot
    write_app('kyra')
    containers = kyra_containers
    stats = [
      stats_json('kyra-runner-1-runner-1', cpu: '0.1%', mem: '50MiB / 4GiB', mem_percent: '1.2%', pids: '20'),
      stats_json('kyra-runner-1-dind-1', cpu: '0.2%', mem: '150MiB / 5GiB', mem_percent: '2.9%', pids: '40')
    ]
    snapshot, = collect(containers: containers, stats: stats)

    assert_equal NOW.iso8601, snapshot['generated_at']
    assert_equal 1, snapshot['summary']['pairs_total']
    assert_equal 1, snapshot['summary']['pairs_running']
    assert_equal 1, snapshot['summary']['runners_online']
    assert_equal 1, snapshot['summary']['runners_idle']
    assert_equal 0, snapshot['summary']['runners_busy']
    assert_equal 0, snapshot['summary']['alerts_critical']
    assert_equal 0, snapshot['summary']['alerts_warning']

    app = snapshot['apps'].first
    assert_equal 'kyra', app['app']
    assert_equal 'd3vkit/kyra_api', app['repo']
    assert_equal 'rails', app['stack']
    assert_equal %w[self-hosted linux kyra], app['labels']
    assert_equal 'ok', app['health']

    pair = app['pairs'].first
    assert_equal 1, pair['index']
    assert_equal 'kyra-mac-runner-1', pair['runner_name']
    assert_equal 'running', pair['containers']['runner']['state']
    assert_equal 3600, pair['containers']['runner']['uptime_seconds']
    assert_equal 'healthy', pair['containers']['dind']['health']
    assert_equal 'idle', pair['lifecycle']['state']
    assert_nil pair['current_job']
    assert_equal true, pair['github']['registered']
    assert_equal 'online', pair['github']['status']
    assert_equal false, pair['github']['busy']
    assert_equal 'ok', pair['health']
    assert_in_delta 0.1, pair['resources']['runner']['cpu_percent'], 0.001
    assert_equal 50 * 1024 * 1024, pair['resources']['runner']['mem_bytes']
    assert_equal 4 * 1024**3, pair['resources']['runner']['mem_limit_bytes']
    assert_equal 'bin/ci-runner kyra reset 1', pair['recovery']['reset']

    assert_equal 'CI', app['latest_run']['name']
    assert_equal 'success', app['latest_run']['conclusion']
    assert_equal 100, app['latest_run']['id']
    jobs = app['latest_run']['jobs']
    assert_equal 2, jobs.length
    assert_equal %w[test auth-e2e], jobs.map { |job| job['name'] }
    assert_equal 9001, jobs.first['id']
    assert_equal 'kyra-mac-runner-1', jobs.first['runner_name']
    assert_equal 0, app['active_jobs'].length
    assert_equal 0, app['queued_jobs'].length
  end

  def test_latest_run_jobs_are_cached_per_run
    write_app('kyra')
    runner = build_runner(containers: kyra_containers)
    collector = RunnerDashboard::Collector.new(
      apps_dir: @apps_dir,
      runner: runner,
      clock: -> { NOW }
    )
    first = collector.collect
    second = collector.collect
    assert_equal 2, first['apps'].first['latest_run']['jobs'].length
    assert_equal 2, second['apps'].first['latest_run']['jobs'].length
    job_calls = runner.calls.count do |argv|
      argv[0] == 'gh' && argv[2] == '/repos/d3vkit/kyra_api/actions/runs/100/jobs?per_page=100'
    end
    assert_equal 1, job_calls
  end

  def test_log_lifecycle_states
    idle = RunnerDashboard::LogLifecycle.parse("2026-12-26 10:54:57Z: Listening for Jobs\n", false)
    assert_equal 'idle', idle['state']
    assert_equal 'Listening for Jobs', idle['last_event']
    assert_equal '2026-12-26T10:54:57Z', idle['last_event_at']

    busy_log = RunnerDashboard::LogLifecycle.parse("2026-12-26 10:55:00Z: Running job: test\n", false)
    assert_equal 'busy', busy_log['state']
    assert_equal 'test', busy_log['current_job']

    busy_worker = RunnerDashboard::LogLifecycle.parse("Listening for Jobs\n", true)
    assert_equal 'busy', busy_worker['state']

    retry_state = RunnerDashboard::LogLifecycle.parse("Retrying until reconnected.\n", false)
    assert_equal 'disconnected', retry_state['state']

    retry_exit = RunnerDashboard::LogLifecycle.parse("listener exit with retryable error, re-launch runner in 5 seconds.\n", false)
    assert_equal 'disconnected', retry_exit['state']

    not_found = RunnerDashboard::LogLifecycle.parse("Registration 123 was not found\n", false)
    assert_equal 'disconnected', not_found['state']

    starting = RunnerDashboard::LogLifecycle.parse("", false)
    assert_equal 'starting', starting['state']
  end

  def test_offline_and_disconnected_alerts
    write_app('kyra')
    gh = default_gh_api
    gh['/repos/d3vkit/kyra_api/actions/runners?per_page=100'] = ok(JSON.generate(
      'total_count' => 1,
      'runners' => [{
        'id' => 42, 'name' => 'kyra-mac-runner-1', 'status' => 'offline', 'busy' => false,
        'labels' => [{ 'name' => 'self-hosted' }]
      }]
    ))
    logs = { 'kyra-runner-1-runner-1' => "WORKER=0\n2026-12-26 10:59:00Z: Retrying until reconnected.\n" }
    snapshot, = collect(containers: kyra_containers, logs: logs, gh_api: gh)

    codes = snapshot['alerts'].map { |a| a['code'] }
    assert_includes codes, 'runner_offline'
    assert_includes codes, 'runner_disconnected'
    assert_equal 2, snapshot['summary']['alerts_critical']
    pair = snapshot['apps'].first['pairs'].first
    assert_equal 'critical', pair['health']
    assert_equal 'disconnected', pair['lifecycle']['state']
  end

  def test_dind_unhealthy_and_runner_not_running
    write_app('kyra')
    containers = kyra_containers(
      runner_overrides: { state: 'restarting', running: false, restarting: true },
      dind_overrides: { health: 'unhealthy' }
    )
    snapshot, = collect(containers: containers)

    codes = snapshot['alerts'].map { |a| a['code'] }
    assert_includes codes, 'runner_not_running'
    assert_includes codes, 'dind_unhealthy'
    assert_equal 'stopped', snapshot['apps'].first['pairs'].first['lifecycle']['state']
    assert_equal 0, snapshot['summary']['pairs_running']
  end

  def test_busy_mismatch_warning
    write_app('kyra')
    gh = default_gh_api
    gh['/repos/d3vkit/kyra_api/actions/runners?per_page=100'] = ok(JSON.generate(
      'total_count' => 1,
      'runners' => [{
        'id' => 42, 'name' => 'kyra-mac-runner-1', 'status' => 'online', 'busy' => true,
        'labels' => [{ 'name' => 'self-hosted' }]
      }]
    ))
    snapshot, = collect(containers: kyra_containers, gh_api: gh)

    codes = snapshot['alerts'].map { |a| a['code'] }
    assert_includes codes, 'busy_mismatch'
    assert_equal 'warning', snapshot['apps'].first['pairs'].first['health']
    assert_equal 1, snapshot['summary']['runners_busy']
  end

  def test_queue_backlog_and_self_hosted_filtering
    write_app('kyra')
    gh = default_gh_api
    gh['/repos/d3vkit/kyra_api/actions/runners?per_page=100'] = ok(JSON.generate(
      'total_count' => 1,
      'runners' => [{
        'id' => 42, 'name' => 'kyra-mac-runner-1', 'status' => 'online', 'busy' => true,
        'labels' => [{ 'name' => 'self-hosted' }]
      }]
    ))
    gh['/repos/d3vkit/kyra_api/actions/runs?per_page=20'] = ok(JSON.generate(
      'total_count' => 2,
      'workflow_runs' => [
        {
          'id' => 100, 'name' => 'CI', 'status' => 'completed', 'conclusion' => 'success',
          'head_branch' => 'main', 'run_number' => 7, 'updated_at' => '2026-12-26T10:50:00Z',
          'html_url' => 'https://github.com/d3vkit/kyra_api/actions/runs/100'
        },
        {
          'id' => 101, 'name' => 'CI', 'status' => 'in_progress', 'conclusion' => nil,
          'head_branch' => 'feature', 'run_number' => 8, 'updated_at' => '2026-12-26T10:55:00Z',
          'html_url' => 'https://github.com/d3vkit/kyra_api/actions/runs/101'
        }
      ]
    ))
    gh['/repos/d3vkit/kyra_api/actions/runs/101/jobs?per_page=100'] = ok(JSON.generate(
      'total_count' => 3,
      'jobs' => [
        {
          'id' => 1, 'name' => 'test', 'status' => 'queued', 'conclusion' => nil,
          'labels' => ['self-hosted', 'linux', 'kyra'], 'runner_name' => nil,
          'started_at' => nil, 'html_url' => 'https://github.com/d3vkit/kyra_api/actions/runs/101/job/1'
        },
        {
          'id' => 2, 'name' => 'lint', 'status' => 'queued', 'conclusion' => nil,
          'labels' => ['ubuntu-latest'], 'runner_name' => nil,
          'started_at' => nil, 'html_url' => 'https://github.com/d3vkit/kyra_api/actions/runs/101/job/2'
        },
        {
          'id' => 3, 'name' => 'scan', 'status' => 'in_progress', 'conclusion' => nil,
          'labels' => ['self-hosted', 'linux', 'kyra'], 'runner_name' => 'kyra-mac-runner-1',
          'started_at' => '2026-12-26T10:56:00Z', 'html_url' => 'https://github.com/d3vkit/kyra_api/actions/runs/101/job/3'
        },
        {
          'id' => 4, 'name' => 'gpu-job', 'status' => 'queued', 'conclusion' => nil,
          'labels' => ['self-hosted', 'linux', 'gpu'], 'runner_name' => nil,
          'started_at' => nil, 'html_url' => 'https://github.com/d3vkit/kyra_api/actions/runs/101/job/4'
        }
      ]
    ))
    logs = { 'kyra-runner-1-runner-1' => "WORKER=1\n2026-12-26 10:56:00Z: Running job: scan\n" }
    snapshot, = collect(containers: kyra_containers, gh_api: gh, logs: logs)

    app = snapshot['apps'].first
    assert_equal 1, app['queued_jobs'].length
    assert_equal 'test', app['queued_jobs'].first['name']
    assert_equal 1, app['active_jobs'].length
    assert_equal 'scan', app['active_jobs'].first['name']
    assert_equal 'scan', app['pairs'].first['current_job']['name']
    assert_equal 'github', app['pairs'].first['current_job']['source']
    assert_equal 1, snapshot['summary']['active_jobs']
    assert_equal 1, snapshot['summary']['queued_jobs']
    codes = snapshot['alerts'].map { |a| a['code'] }
    assert_includes codes, 'queue_backlog'
  end

  def test_gh_missing_falls_back_to_pat_for_runners_and_redacts_secret
    write_app('kyra', secret: 'ghp_super_secret_value')
    curl = {
      'https://api.github.com/repos/d3vkit/kyra_api/actions/runners?per_page=100' =>
        ok(JSON.generate(
          'total_count' => 1,
          'runners' => [{
            'id' => 42, 'name' => 'kyra-mac-runner-1', 'status' => 'online', 'busy' => false,
            'labels' => [{ 'name' => 'self-hosted' }]
          }]
        ) + "\n200")
    }
    runner = FakeRunner.new do |argv|
      case argv[0]
      when 'docker'
        case argv[1]
        when 'ps' then ok(containers_ids(kyra_containers))
        when 'inspect' then ok(JSON.generate(kyra_containers))
        when 'exec' then ok("WORKER=0\n2026-12-26 10:54:57Z: Listening for Jobs\n")
        when 'stats' then ok('')
        end
      when 'gh'
        fail_result('gh not found')
      when 'curl'
        handler = curl[argv.last]
        handler || fail_result('curl failed with ghp_super_secret_value')
      end
    end
    snapshot, = collect(containers: kyra_containers, runner: runner)

    pair = snapshot['apps'].first['pairs'].first
    assert_equal 'online', pair['github']['status']
    app = snapshot['apps'].first
    assert_includes app['github_errors']['runs'].to_s, 'gh unavailable'
    codes = snapshot['alerts'].map { |a| a['code'] }
    assert_includes codes, 'github_runs_error'
    refute_includes JSON.generate(snapshot), 'ghp_super_secret_value'
  end

  def test_configured_app_with_no_pairs_warns
    write_app('kyra')
    snapshot, = collect(containers: [])

    codes = snapshot['alerts'].map { |a| a['code'] }
    assert_includes codes, 'no_pairs_running'
    assert_equal 0, snapshot['summary']['pairs_total']
    assert_equal 'warning', snapshot['apps'].first['health']
  end

  def test_unconfigured_app_skips_github_and_reports_info
    write_app('cooldown', secret: nil, stack: 'expo')
    runner = FakeRunner.new do |argv|
      if argv[0] == 'docker' && argv[1] == 'ps'
        ok('')
      else
        fail_result("unexpected command in unconfigured app test: #{argv.inspect}")
      end
    end
    snapshot, = collect(containers: [], runner: runner)

    app = snapshot['apps'].first
    refute app['configured']
    assert_empty app['pairs']
    assert_equal 0, app['active_jobs'].length
    codes = snapshot['alerts'].map { |a| a['code'] }
    assert_includes codes, 'not_configured'
    refute(runner.calls.any? { |argv| argv[0] == 'gh' || argv[0] == 'curl' })
  end

  def test_unknown_compose_project_is_warned
    write_app('kyra')
    containers = kyra_containers + [
      container_json(id: 'c-x', name: 'mystery-runner-3-runner-1', project: 'mystery-runner-3', service: 'runner')
    ]
    snapshot, = collect(containers: containers)

    assert_equal ['mystery-runner-3'], snapshot['unknown_pairs']
    codes = snapshot['alerts'].map { |a| a['code'] }
    assert_includes codes, 'unknown_pair'
  end

  def test_hyphenated_app_and_second_pair_mapping
    write_app('terminal-ai', stack: 'godot', labels: 'self-hosted,linux,terminal-ai', runner_name: 'terminal-ai-mac-runner')
    project = 'terminal-ai-runner-2'
    containers = [
      container_json(id: 'c1', name: "#{project}-runner-1", project: project, service: 'runner'),
      container_json(id: 'c2', name: "#{project}-dind-1", project: project, service: 'dind', health: 'healthy')
    ]
    # Stub the GitHub answers for this app.
    gh = {
      '/repos/d3vkit/terminal-ai/actions/runners?per_page=100' => ok(JSON.generate('total_count' => 0, 'runners' => [])),
      '/repos/d3vkit/terminal-ai/actions/runs?per_page=20' => ok(JSON.generate('total_count' => 0, 'workflow_runs' => []))
    }
    snapshot, = collect(containers: containers, gh_api: gh)

    app = snapshot['apps'].first
    assert_equal 'terminal-ai', app['app']
    pair = app['pairs'].first
    assert_equal 2, pair['index']
    assert_equal 'terminal-ai-mac-runner-2', pair['runner_name']
    assert_equal 'terminal-ai-runner-2', pair['project']
  end

  def test_component_failures_are_reported_without_crashing
    write_app('kyra')
    runner = FakeRunner.new do |argv|
      case argv[0]
      when 'docker'
        fail_result('Cannot connect to the Docker daemon')
      when 'gh'
        fail_result('gh: authentication required')
      else
        fail_result('unexpected')
      end
    end
    snapshot, = collect(containers: [], runner: runner)

    assert_equal false, snapshot['errors'].empty?
    assert(snapshot['errors'].any? { |e| e['source'] == 'docker' })
    alert_codes = snapshot['alerts'].map { |a| a['code'] }
    assert_includes alert_codes, 'no_pairs_running'
    assert_includes alert_codes, 'github_runners_error'
    assert_includes alert_codes, 'github_runs_error'
  end

  def containers_ids(containers)
    containers.map { |c| c['Id'] }.join("\n")
  end

  def test_idle_runner_does_not_show_stale_log_current_job
    write_app('kyra')
    logs = { 'kyra-runner-1-runner-1' => "WORKER=0\n2026-12-26 10:55:00Z: Running job: test\n2026-12-26 10:55:30Z: completed with result: Succeeded\n" }
    snapshot, = collect(containers: kyra_containers, logs: logs)
    pair = snapshot['apps'].first['pairs'].first
    assert_equal 'idle', pair['lifecycle']['state']
    assert_equal 'test', pair['lifecycle']['current_job']
    assert_nil pair['current_job']
  end

  def test_job_log_reads_live_pages_from_running_runner
    write_app('kyra')
    log_text = "2026-12-26T11:22:40Z ##[group]Run RSpec\n2026-12-26T11:22:41Z 12 examples, 0 failures\n"
    runner = FakeRunner.new do |argv|
      if argv[0] == 'docker' && argv[1] == 'exec' && argv[2] == 'kyra-runner-1-runner-1'
        ok(log_text)
      else
        fail_result("unexpected command: #{argv.inspect}")
      end
    end
    result = job_collector(runner).job_log('kyra', 160, active_snapshot)

    assert_equal true, result['available']
    assert_equal 'runner-log', result['source']
    assert_equal 'running', result['state']
    assert_includes result['content'], '12 examples, 0 failures'
    assert_equal 'test', result['job']['name']
    assert_equal 160, result['job']['id']
    assert_equal NOW.iso8601, result['fetched_at']
    refute(result['truncated'])
  end

  def test_job_log_falls_back_to_github_for_completed_job_and_strips_bom
    write_app('kyra')
    runner = FakeRunner.new do |argv|
      if argv[0] == 'gh' && argv[1] == 'api' && argv[2] == '/repos/d3vkit/kyra_api/actions/jobs/999/logs'
        ok("\uFEFF2026-12-26T11:00:00Z 5 examples, 0 failures\n")
      else
        fail_result("unexpected command: #{argv.inspect}")
      end
    end
    snapshot = { 'apps' => [{ 'app' => 'kyra', 'active_jobs' => [], 'pairs' => [] }] }
    result = job_collector(runner).job_log('kyra', 999, snapshot)

    assert_equal true, result['available']
    assert_equal 'github', result['source']
    assert_equal 'completed', result['state']
    assert_equal "2026-12-26T11:00:00Z 5 examples, 0 failures\n", result['content']
    refute(result['content'].start_with?("\uFEFF"))
  end

  def test_job_log_waiting_when_running_runner_has_no_pages_yet
    write_app('kyra')
    runner = FakeRunner.new do |argv|
      if argv[0] == 'docker' && argv[1] == 'exec'
        ok('')
      else
        fail_result("unexpected command: #{argv.inspect}")
      end
    end
    result = job_collector(runner).job_log('kyra', 160, active_snapshot)

    assert_equal false, result['available']
    assert_equal 'running', result['state']
    assert_includes result['error'], 'waiting for log output'
    assert_empty result['content']
    refute(runner.calls.any? { |argv| argv[0] == 'gh' })
  end

  def test_job_log_truncates_to_tail_and_redacts_secrets
    write_app('kyra', secret: 'ghp_log_secret')
    log_text = ('A' * 300_000) + "\nghp_log_secret LAST LINE\n"
    runner = FakeRunner.new do |argv|
      if argv[0] == 'docker' && argv[1] == 'exec'
        ok(log_text)
      else
        fail_result("unexpected command: #{argv.inspect}")
      end
    end
    result = job_collector(runner).job_log('kyra', 160, active_snapshot)

    assert_equal true, result['available']
    assert_equal true, result['truncated']
    assert_operator result['bytes'], :<=, RunnerDashboard::Collector::MAX_LOG_BYTES
    assert_operator result['total_bytes'], :>=, 300_000
    assert_includes result['content'], 'LAST LINE'
    refute_includes result['content'], 'ghp_log_secret'
    assert_includes result['content'], '[REDACTED]'
  end

  def test_job_log_reports_unknown_app
    result = job_collector(FakeRunner.new { |argv| fail_result("unexpected #{argv.inspect}") }).job_log('nope', 1, nil)
    assert_equal false, result['available']
    assert_includes result['error'], 'unknown app'
  end

  def test_autoscale_config_parsed_when_min_and_max_set
    write_app('kyra', autoscale_min: 1, autoscale_max: 3)
    snapshot, = collect(containers: kyra_containers)
    app = snapshot['apps'].first
    assert_equal({ 'enabled' => true, 'min' => 1, 'max' => 3, 'error' => nil }, app['autoscale'])
    assert_equal 0, snapshot['alerts'].count { |a| a['code'] == 'autoscale_config' }
  end

  def test_autoscale_config_defaults_min_to_one
    write_app('kyra', autoscale_max: 2)
    snapshot, = collect(containers: kyra_containers)
    app = snapshot['apps'].first
    assert_equal true, app['autoscale']['enabled']
    assert_equal 1, app['autoscale']['min']
    assert_equal 2, app['autoscale']['max']
  end

  def test_autoscale_config_disabled_when_unset
    write_app('kyra')
    snapshot, = collect(containers: kyra_containers)
    assert_equal({ 'enabled' => false, 'min' => nil, 'max' => nil, 'error' => nil },
                 snapshot['apps'].first['autoscale'])
  end

  def test_autoscale_config_errors_are_reported_and_disable_it
    cases = [
      { min: 1, max: 21, error: 'must be <= 20' },
      { min: 3, max: 2, error: 'must be <= CI_RUNNER_MAX' },
      { min: 1, max: nil, error: 'without CI_RUNNER_MAX' },
      { min: 'x', max: 2, error: 'must be an integer' }
    ]
    cases.each do |c|
      write_app('kyra', autoscale_min: c[:min], autoscale_max: c[:max])
      snapshot, = collect(containers: kyra_containers)
      app = snapshot['apps'].first
      assert_equal false, app['autoscale']['enabled'], c.inspect
      assert_includes app['autoscale']['error'], c[:error], c.inspect
      assert(snapshot['alerts'].any? { |a| a['code'] == 'autoscale_config' && a['severity'] == 'warning' })
    end
  end
end
