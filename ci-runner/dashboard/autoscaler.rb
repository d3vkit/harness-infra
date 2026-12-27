#!/usr/bin/env ruby
# frozen_string_literal: true

# Reconciles autoscaled apps on each dashboard snapshot (VEN-1614).
#
# Desired pairs = clamp(max(busy pairs, active jobs) + queued jobs, CI_RUNNER_MIN, CI_RUNNER_MAX).
# Capacity counts only running runner+dind pairs, so a stopped pair is not mistaken for a live
# runner. Scaling up calls the additive `ci-runner <app> up N` (--no-recreate), so running pairs
# are untouched. Scaling down removes the highest-numbered idle live pair after it has stayed
# idle for the grace window, through `ci-runner <app> down-pair N`, which re-checks GitHub busy
# before stopping the pair. Any GitHub read error, Docker collection error, or stale snapshot
# skips the app entirely.
#
# Ruby 2.6 syntax floor (see collector.rb).

module RunnerDashboard
  class Autoscaler
    DEFAULT_COOLDOWN_SECONDS = 30
    DEFAULT_IDLE_SECONDS = 300

    def initialize(options = {})
      @actions = options.fetch(:actions)
      @clock = options.fetch(:clock, -> { Time.now.utc })
      @logger = options[:logger]
      @cooldown = options.fetch(:cooldown, DEFAULT_COOLDOWN_SECONDS)
      @idle_seconds = options.fetch(:idle_seconds, DEFAULT_IDLE_SECONDS)
      @last_attempt_at = {}
      @idle_since = {}
      @idle_tail = {}
    end

    # One reconcile pass over a collector snapshot. Returns the actions started.
    def tick(snapshot)
      return [] unless snapshot.is_a?(Hash)
      return [] if snapshot['stale'] == true
      return [] if docker_errors?(snapshot)

      started = []
      (snapshot['apps'] || []).each do |app|
        begin
          result = reconcile(app)
          started << result if result
        rescue StandardError => e
          log("autoscale #{app['app']}: reconcile failed: #{e.class}: #{e.message}")
        end
      end
      started
    end

    private

    def reconcile(app)
      config = app['autoscale']
      return nil unless config.is_a?(Hash) && config['enabled'] == true && config['error'].nil?
      name = app['app'].to_s
      return nil if name.empty?
      return nil unless app['configured'] == true
      errors = app['github_errors'] || {}
      return nil if errors['runners'] || errors['runs']

      min = config['min'].to_i
      max = config['max'].to_i
      return nil if max < 1 || min < 1 || min > max

      pairs = app['pairs'] || []
      live_pairs = pairs.select { |pair| pair_running?(pair) }
      count = live_pairs.length
      busy = live_pairs.count { |pair| pair_busy?(pair) }
      active = (app['active_jobs'] || []).length
      queued = (app['queued_jobs'] || []).length
      demand = [busy, active].max + queued
      desired = [[demand, min].max, max].min
      now = @clock.call

      if desired > count
        clear_idle(name)
        return nil unless cooldown_ok?(name, now)
        payload = { 'app' => name, 'command' => 'up', 'replicas' => desired, 'confirm' => true }
        # Existing pair containers prove the runner image is already built; skip the
        # build so a scale-up burst cannot fail on registry flakiness.
        payload['skip_build'] = true if pairs.any?
        return start_action(name, payload, now,
                            "scale up #{count}→#{desired} pair(s) (active=#{active} busy=#{busy} queued=#{queued})")
      end

      if desired < count
        tail = live_pairs.max_by { |pair| pair['index'].to_i }
        return nil unless tail
        if pair_busy?(tail)
          clear_idle(name)
          return nil
        end
        tail_index = tail['index'].to_i
        unless @idle_tail[name] == tail_index && @idle_since[name]
          @idle_tail[name] = tail_index
          @idle_since[name] = now
        end
        return nil if now - @idle_since[name] < @idle_seconds
        return nil unless cooldown_ok?(name, now)
        result = start_action(name, {
          'app' => name, 'command' => 'down-pair', 'index' => tail_index, 'confirm' => true
        }, now, "scale down #{count}→#{desired} pair(s) (stop idle pair #{tail_index})")
        clear_idle(name) if result
        return result
      end

      clear_idle(name)
      nil
    end

    def pair_running?(pair)
      containers = pair['containers']
      return false unless containers.is_a?(Hash)
      runner = containers['runner']
      return false unless container_running?(runner)
      dind = containers['dind']
      return true unless dind.is_a?(Hash)
      container_running?(dind)
    end

    def container_running?(container)
      return false unless container.is_a?(Hash)
      container['running'] == true || container['state'] == 'running'
    end

    def pair_busy?(pair)
      return true if pair['current_job']
      lifecycle = pair['lifecycle'] || {}
      return true if lifecycle['state'] == 'busy'
      github = pair['github'] || {}
      github['busy'] == true
    end

    def docker_errors?(snapshot)
      (snapshot['errors'] || []).any? do |error|
        source = error['source'].to_s
        source == 'docker' || source.start_with?('docker:')
      end
    end

    def cooldown_ok?(name, now)
      last = @last_attempt_at[name]
      last.nil? || (now - last) >= @cooldown
    end

    def clear_idle(name)
      @idle_since.delete(name)
      @idle_tail.delete(name)
    end

    def start_action(name, payload, now, description)
      result = @actions.start(payload, 'runner')
      @last_attempt_at[name] = now
      if result.is_a?(Hash) && result[:ok] == false
        log("autoscale #{name}: #{description} skipped: #{result[:error]}") unless result[:status] == 409
        return nil
      end
      log("autoscale #{name}: #{description}")
      {
        'app' => name,
        'payload' => payload,
        'description' => description,
        'run_id' => result.is_a?(Hash) ? result['id'] : nil
      }
    rescue StandardError => e
      @last_attempt_at[name] = now
      log("autoscale #{name}: #{description} failed: #{e.class}: #{e.message}")
      nil
    end

    def log(message)
      @logger.puts("runner-autoscaler: #{message}") if @logger
    rescue StandardError
      nil
    end
  end
end
