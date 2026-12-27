#!/usr/bin/env ruby
# frozen_string_literal: true

require 'minitest/autorun'
require 'time'
require_relative '../autoscaler'

class FakeScaleActions
  attr_reader :starts
  attr_accessor :result

  def initialize(result = nil)
    @starts = []
    @result = result
  end

  def start(payload, action)
    @starts << { 'payload' => payload, 'action' => action }
    return @result.call(payload, action) if @result.respond_to?(:call)
    @result || { 'id' => @starts.length, 'status' => 'running' }
  end
end

class MutableClock
  attr_accessor :now

  def initialize(time)
    @now = time
  end

  def call
    @now
  end

  def advance(seconds)
    @now += seconds
  end
end

class AutoscalerTest < Minitest::Test
  NOW = Time.utc(2026, 12, 27, 1, 0, 0)

  def setup
    @clock = MutableClock.new(NOW)
    @actions = FakeScaleActions.new
    @autoscaler = RunnerDashboard::Autoscaler.new(actions: @actions, clock: @clock, cooldown: 30, idle_seconds: 300)
  end

  def snapshot(pairs: 1, busy_indices: [], stopped_indices: [], active: 0, queued: 0, min: 1, max: 2,
               enabled: true, error: nil, configured: true, github_errors: {}, errors: [])
    pair_list = (1..pairs).map do |index|
      busy = busy_indices.include?(index)
      stopped = stopped_indices.include?(index)
      state = stopped ? 'exited' : 'running'
      {
        'index' => index,
        'runner_name' => "kyra-mac-runner-#{index}",
        'containers' => {
          'runner' => { 'running' => !stopped, 'state' => state },
          'dind' => { 'running' => !stopped, 'state' => state }
        },
        'current_job' => busy ? { 'id' => index } : nil,
        'lifecycle' => { 'state' => busy ? 'busy' : 'idle' },
        'github' => { 'registered' => true, 'status' => 'online', 'busy' => busy }
      }
    end
    {
      'generated_at' => @clock.call.utc.iso8601,
      'stats' => {},
      'errors' => errors,
      'alerts' => [],
      'apps' => [{
        'app' => 'kyra',
        'configured' => configured,
        'autoscale' => { 'enabled' => enabled, 'min' => min, 'max' => max, 'error' => error },
        'pairs' => pair_list,
        'active_jobs' => (1..active).map { |i| { 'id' => i } },
        'queued_jobs' => (1..queued).map { |i| { 'id' => 100 + i } },
        'github_errors' => github_errors
      }]
    }
  end

  def test_scales_up_when_demand_exceeds_pairs_and_respects_max
    started = @autoscaler.tick(snapshot(pairs: 1, busy_indices: [1], active: 1, queued: 1, max: 2))
    assert_equal 1, started.length
    assert_equal 1, @actions.starts.length
    assert_equal 'runner', @actions.starts.first['action']
    assert_equal({ 'app' => 'kyra', 'command' => 'up', 'replicas' => 2, 'confirm' => true,
                   'skip_build' => true }, @actions.starts.first['payload'])

    @actions.starts.clear
    @clock.advance(30)
    @autoscaler.tick(snapshot(pairs: 1, busy_indices: [1], active: 1, queued: 4, max: 2))
    assert_equal 2, @actions.starts.first['payload']['replicas']
  end

  def test_scales_up_to_min_when_no_demand
    started = @autoscaler.tick(snapshot(pairs: 0, min: 1, max: 2))
    assert_equal 1, started.length
    assert_equal 1, @actions.starts.first['payload']['replicas']
    refute @actions.starts.first['payload'].key?('skip_build')
  end

  def test_stopped_pair_is_not_live_capacity_and_is_not_stopped
    @autoscaler.tick(snapshot(pairs: 2, stopped_indices: [1], min: 1, max: 2))
    @clock.advance(400)
    assert_empty @autoscaler.tick(snapshot(pairs: 2, stopped_indices: [1], min: 1, max: 2))
    assert_empty @actions.starts

    @clock.advance(30)
    started = @autoscaler.tick(snapshot(pairs: 2, stopped_indices: [1], queued: 2, min: 1, max: 2))
    assert_equal 1, started.length
    assert_equal 2, @actions.starts.first['payload']['replicas']
    assert_equal true, @actions.starts.first['payload']['skip_build']
  end

  def test_does_not_scale_when_demand_matches_or_below_pairs
    assert_empty @autoscaler.tick(snapshot(pairs: 2, busy_indices: [1], active: 1, queued: 1, max: 2))
    assert_empty @actions.starts

    assert_empty @autoscaler.tick(snapshot(pairs: 2, active: 0, queued: 2, max: 2))
    assert_empty @actions.starts
  end

  def test_respects_cooldown_between_actions
    @autoscaler.tick(snapshot(pairs: 1, busy_indices: [1], active: 1, queued: 1, max: 2))
    assert_equal 1, @actions.starts.length

    @clock.advance(15)
    assert_empty @autoscaler.tick(snapshot(pairs: 1, busy_indices: [1], active: 1, queued: 1, max: 2))
    assert_equal 1, @actions.starts.length

    @clock.advance(20)
    assert_equal 1, @autoscaler.tick(snapshot(pairs: 1, busy_indices: [1], active: 1, queued: 1, max: 2)).length
    assert_equal 2, @actions.starts.length
  end

  def test_scales_down_idle_tail_pair_only_after_idle_window
    @autoscaler.tick(snapshot(pairs: 2, min: 1, max: 2))
    assert_empty @actions.starts

    @clock.advance(299)
    @autoscaler.tick(snapshot(pairs: 2, min: 1, max: 2))
    assert_empty @actions.starts

    @clock.advance(1)
    started = @autoscaler.tick(snapshot(pairs: 2, min: 1, max: 2))
    assert_equal 1, started.length
    assert_equal({ 'app' => 'kyra', 'command' => 'down-pair', 'index' => 2, 'confirm' => true },
                 @actions.starts.first['payload'])

    @clock.advance(30)
    @autoscaler.tick(snapshot(pairs: 1, min: 1, max: 2))
    assert_equal 1, @actions.starts.length
  end

  def test_does_not_scale_down_busy_tail_and_resets_idle_timer
    @autoscaler.tick(snapshot(pairs: 2, busy_indices: [2], active: 1, min: 1, max: 2))
    @clock.advance(400)
    @autoscaler.tick(snapshot(pairs: 2, busy_indices: [2], active: 1, min: 1, max: 2))
    assert_empty @actions.starts

    @autoscaler.tick(snapshot(pairs: 2, min: 1, max: 2))
    @clock.advance(299)
    @autoscaler.tick(snapshot(pairs: 2, min: 1, max: 2))
    assert_empty @actions.starts
    @clock.advance(1)
    assert_equal 1, @autoscaler.tick(snapshot(pairs: 2, min: 1, max: 2)).length
  end

  def test_skips_stale_snapshots_docker_errors_github_errors_and_disabled_configs
    assert_empty @autoscaler.tick(snapshot.merge('stale' => true))
    assert_empty @autoscaler.tick(snapshot(pairs: 1, busy_indices: [1], queued: 2,
                                           errors: [{ 'source' => 'docker', 'message' => 'timeout' }]))
    assert_empty @autoscaler.tick(snapshot(pairs: 1, busy_indices: [1], queued: 2, github_errors: { 'runs' => 'boom' }))
    assert_empty @autoscaler.tick(snapshot(pairs: 1, busy_indices: [1], queued: 2, github_errors: { 'runners' => 'boom' }))
    assert_empty @autoscaler.tick(snapshot(pairs: 1, busy_indices: [1], queued: 2, enabled: false))
    assert_empty @autoscaler.tick(snapshot(pairs: 1, busy_indices: [1], queued: 2, enabled: false, error: 'bad config'))
    assert_empty @autoscaler.tick(snapshot(pairs: 1, busy_indices: [1], queued: 2, configured: false))
    assert_empty @actions.starts
  end

  def test_action_conflict_is_retried_after_cooldown
    @actions.result = { ok: false, error: 'a runner action is already in progress for kyra', status: 409 }
    assert_empty @autoscaler.tick(snapshot(pairs: 1, busy_indices: [1], active: 1, queued: 1, max: 2))
    assert_equal 1, @actions.starts.length

    @actions.result = nil
    @clock.advance(15)
    assert_empty @autoscaler.tick(snapshot(pairs: 1, busy_indices: [1], active: 1, queued: 1, max: 2))
    @clock.advance(20)
    assert_equal 1, @autoscaler.tick(snapshot(pairs: 1, busy_indices: [1], active: 1, queued: 1, max: 2)).length
  end
end
