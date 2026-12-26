#!/usr/bin/env ruby
# frozen_string_literal: true

require 'minitest/autorun'
require 'time'
require_relative '../actions'

class FakeExecutor
  attr_reader :calls

  def initialize(&block)
    @block = block
    @calls = []
  end

  def call(handle, argv, env, chdir, on_output, timeout)
    @calls << { handle: handle, argv: argv, env: env, chdir: chdir, timeout: timeout }
    @block.call(handle, argv, env, chdir, on_output, timeout)
  end
end

class ActionsTest < Minitest::Test
  NOW = Time.utc(2026, 12, 26, 12, 0, 0)
  SCRIPT = '/tmp/repo/script/archive_done_linear_tickets.rb'

  def make_runner(executor = nil, env: { 'SHELL' => '/bin/zsh' })
    RunnerDashboard::ActionRunner.new(
      script_path: SCRIPT,
      repo_root: '/tmp/repo',
      ruby_bin: 'ruby',
      env: env,
      clock: -> { NOW },
      executor: executor || FakeExecutor.new { |_h, _a, _e, _c, _o, _t| { exit_code: 0, canceled: false, timed_out: false, error: nil } }
    )
  end

  def wait_for_finish(runner, id)
    100.times do
      run = runner.run_detail(id)
      return run if run && run['status'] != 'running'
      sleep 0.02
    end
    flunk "run #{id} did not finish"
  end

  def test_build_plan_dry_run_flags
    runner = make_runner
    plan = runner.build_plan(
      'teams' => 'ven, wha',
      'projects' => ['Live Transcription'],
      'states' => ['completed', 'canceled'],
      'threshold' => 20,
      'keep' => 3,
      'all' => false,
      'dry_run' => true,
      'confirm' => false
    )
    assert_equal true, plan[:ok]
    argv = plan[:argv]
    assert_equal 'ruby', argv[0]
    assert_equal SCRIPT, argv[1]
    assert_equal %w[--team VEN --team WHA --project], argv[2, 5]
    assert_includes argv, 'Live Transcription'
    assert_equal %w[--state completed --state canceled], argv[argv.index('--state'), 4]
    assert_equal %w[--threshold 20], argv[argv.index('--threshold'), 2]
    assert_equal %w[--keep 3], argv[argv.index('--keep'), 2]
    assert_includes argv, '--dry-run'
    refute_includes argv, '--all'
    refute_includes argv, '--yes'
    assert_equal %w[VEN WHA], plan[:options]['teams']
    assert_equal 'dry-run', plan[:options]['dry_run'] ? 'dry-run' : 'archive'
  end

  def test_build_plan_requires_confirm_for_execute
    runner = make_runner
    plan = runner.build_plan('dry_run' => false, 'confirm' => false)
    assert_equal false, plan[:ok]
    assert_includes plan[:error], 'confirm=true is required'

    plan = runner.build_plan('dry_run' => false, 'confirm' => true, 'states' => ['completed'])
    assert_equal true, plan[:ok]
    refute_includes plan[:argv], '--dry-run'
    refute_includes plan[:argv], '--yes'
  end

  def test_build_plan_whole_workspace_all_needs_yes_only_on_execute
    runner = make_runner
    dry = runner.build_plan('all' => true, 'dry_run' => true)
    assert_equal true, dry[:ok]
    assert_includes dry[:argv], '--all'
    refute_includes dry[:argv], '--yes'

    exec_plan = runner.build_plan('all' => true, 'dry_run' => false, 'confirm' => true)
    assert_equal true, exec_plan[:ok]
    assert_includes exec_plan[:argv], '--all'
    assert_includes exec_plan[:argv], '--yes'

    scoped = runner.build_plan('all' => true, 'dry_run' => false, 'confirm' => true, 'teams' => ['VEN'])
    assert_equal true, scoped[:ok]
    assert_includes scoped[:argv], '--all'
    refute_includes scoped[:argv], '--yes'
  end

  def test_build_plan_rejects_invalid_options
    runner = make_runner
    assert_includes runner.build_plan(nil)[:error], 'JSON object'
    assert_includes runner.build_plan('bogus' => 1, 'dry_run' => true)[:error], 'unknown option'
    assert_includes runner.build_plan('states' => [], 'dry_run' => true)[:error], 'at least one closed state'
    assert_includes runner.build_plan('states' => ['backlog'], 'dry_run' => true)[:error], 'invalid state'
    assert_includes runner.build_plan('teams' => ['bad team'], 'dry_run' => true)[:error], 'invalid team key'
    assert_includes runner.build_plan('threshold' => -1, 'dry_run' => true)[:error], 'threshold must be >= 0'
    assert_includes runner.build_plan('keep' => 'abc', 'dry_run' => true)[:error], 'keep must be an integer'
    assert_includes runner.build_plan('projects' => ['-oops'], 'dry_run' => true)[:error], 'invalid project'
  end

  def test_start_captures_output_and_transitions_to_succeeded
    executor = FakeExecutor.new do |_handle, _argv, _env, _chdir, output, _timeout|
      output.call("Scope: all teams in the workspace\n")
      output.call("Done. Archived: 2 | Failed: 0 (dry-run)\n")
      { exit_code: 0, canceled: false, timed_out: false, error: nil }
    end
    runner = make_runner(executor)
    run = runner.start('dry_run' => true)
    assert_equal 1, run['id']
    assert_equal 'running', run['status']
    finished = wait_for_finish(runner, 1)
    assert_equal 'succeeded', finished['status']
    assert_equal 0, finished['exit_code']
    assert_includes finished['output'], 'Done. Archived: 2'
    assert_equal NOW.iso8601, finished['started_at']
    assert_equal NOW.iso8601, finished['finished_at']
    assert_equal 'dry-run', finished['mode']
    assert_equal 'ruby', executor.calls.first[:argv][0]
    assert_equal '/tmp/repo', executor.calls.first[:chdir]
    summary = runner.summary
    assert_equal false, summary['running']
    assert_nil summary['current_run_id']
    assert_equal 1, summary['runs'].length
    assert_equal 'succeeded', summary['runs'].first['status']
  end

  def test_start_rejects_non_confirm_execute_without_spawning
    executor = FakeExecutor.new { |_h, _a, _e, _c, _o, _t| flunk 'executor must not run' }
    runner = make_runner(executor)
    result = runner.start('dry_run' => false, 'confirm' => false)
    assert_equal false, result[:ok]
    assert_equal 400, result[:status]
    assert_empty executor.calls
  end

  def test_concurrent_run_is_rejected
    gate = Queue.new
    executor = FakeExecutor.new do |_handle, _argv, _env, _chdir, output, _timeout|
      output.call("working\n")
      gate.pop
      { exit_code: 0, canceled: false, timed_out: false, error: nil }
    end
    runner = make_runner(executor)
    first = runner.start('dry_run' => true)
    sleep 0.02
    second = runner.start('dry_run' => true)
    assert_equal false, second[:ok]
    assert_equal 409, second[:status]
    gate << :go
    finished = wait_for_finish(runner, first['id'])
    assert_equal 'succeeded', finished['status']
    third = runner.start('dry_run' => true)
    assert_equal 2, third['id']
  end

  def test_cancel_marks_run_canceled
    executor = FakeExecutor.new do |handle, _argv, _env, _chdir, output, _timeout|
      output.call("working\n")
      until handle.cancel_requested
        sleep 0.01
      end
      { exit_code: nil, canceled: true, timed_out: false, error: nil }
    end
    runner = make_runner(executor)
    run = runner.start('dry_run' => true)
    sleep 0.02
    result = runner.cancel(run['id'])
    assert_equal true, result[:ok]
    finished = wait_for_finish(runner, run['id'])
    assert_equal 'canceled', finished['status']
    assert_equal true, finished['canceled']
    assert_equal 404, runner.cancel(999)[:status]
  end

  def test_failure_modes_and_unknown_detail
    executor = FakeExecutor.new { |_h, _a, _e, _c, _o, _t| { exit_code: 2, canceled: false, timed_out: false, error: nil } }
    runner = make_runner(executor)
    run = runner.start('dry_run' => true)
    finished = wait_for_finish(runner, run['id'])
    assert_equal 'failed', finished['status']
    assert_equal 2, finished['exit_code']
    assert_includes finished['error'], 'status 2'
    assert_nil runner.run_detail(999)
  end

  def test_output_is_redacted_and_truncated
    secret = 'lin_api_test_secret_value'
    big = ('X' * 1000 + "\n") * 300
    executor = FakeExecutor.new do |_handle, _argv, _env, _chdir, output, _timeout|
      output.call("key=#{secret}\n")
      output.call(big)
      output.call("LAST LINE\n")
      { exit_code: 0, canceled: false, timed_out: false, error: nil }
    end
    runner = make_runner(executor, env: { 'SHELL' => '/bin/zsh', 'LINEAR_API_KEY' => secret })
    run = runner.start('dry_run' => true)
    finished = wait_for_finish(runner, run['id'])
    assert_equal true, finished['truncated']
    assert_operator finished['bytes'], :<=, RunnerDashboard::ActionRunner::MAX_OUTPUT_BYTES
    assert_includes finished['output'], 'LAST LINE'
    refute_includes finished['output'], secret
    refute_includes finished['output'], 'lin_api_test_secret_value'
  end

  def test_history_is_capped
    runner = make_runner
    11.times do
      run = runner.start('dry_run' => true)
      wait_for_finish(runner, run['id'])
    end
    runs = runner.summary['runs']
    assert_equal RunnerDashboard::ActionRunner::MAX_RUNS, runs.length
    assert_equal 11, runs.first['id']
    assert_equal 2, runs.last['id']
  end
end
