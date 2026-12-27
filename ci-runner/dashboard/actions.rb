# frozen_string_literal: true

# Runs maintenance/recovery commands on behalf of the local dashboard.
# Supports named actions with validated, argv-only options, background
# execution, live captured output, per-key concurrency, and cancellation:
#
#   archive — the shared Linear ticket archiver
#             (script/archive_done_linear_tickets.rb)
#   runner  — runner recovery/scale commands via ci-runner/bin/ci-runner
#             (reset / up / down for one app)
#
# Ruby 2.6 syntax floor (see collector.rb).

require 'json'
require 'rbconfig'
require 'time'

module RunnerDashboard
  class RunHandle
    attr_accessor :pid, :cancel_requested

    def initialize
      @pid = nil
      @cancel_requested = false
    end
  end

  # Spawns a command with its stdout/stderr merged into one pipe and streams
  # chunks to the caller. Cancellation is checked on every select loop (max
  # 0.2s) and kills the whole process group.
  class StreamingExecutor
    def call(handle, argv, env, chdir, on_output, timeout)
      out_r, out_w = IO.pipe
      pid = nil
      begin
        pid = Process.spawn(env, *argv, chdir: chdir, in: File::NULL, out: out_w, err: out_w, pgroup: true)
        handle.pid = pid
        out_w.close
        deadline = monotonic + timeout
        loop do
          if handle.cancel_requested
            terminate(pid)
            return { exit_code: nil, canceled: true, timed_out: false, error: nil }
          end
          remaining = deadline - monotonic
          if remaining <= 0
            terminate(pid)
            return { exit_code: nil, canceled: false, timed_out: true, error: "timed out after #{timeout}s" }
          end
          ready = IO.select([out_r], nil, nil, [remaining, 0.2].min)
          next unless ready
          begin
            chunk = out_r.read_nonblock(65_536)
            on_output.call(chunk) unless chunk.empty?
          rescue IO::WaitReadable
            nil
          rescue EOFError
            break
          end
        end
        status = wait_for(pid, deadline)
        if status.nil?
          terminate(pid)
          if handle.cancel_requested
            return { exit_code: nil, canceled: true, timed_out: false, error: nil }
          end
          return { exit_code: nil, canceled: false, timed_out: true, error: "timed out after #{timeout}s" }
        end
        { exit_code: status.exitstatus, canceled: handle.cancel_requested, timed_out: false, error: nil }
      rescue Errno::ENOENT => e
        { exit_code: nil, canceled: false, timed_out: false, error: "could not start #{argv[0]}: #{e.message}" }
      rescue StandardError => e
        { exit_code: nil, canceled: false, timed_out: false, error: "#{e.class}: #{e.message}" }
      ensure
        close_quietly(out_r)
        close_quietly(out_w)
      end
    end

    private

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def wait_for(pid, deadline)
      loop do
        wpid, status = Process.waitpid2(pid, Process::WNOHANG)
        return status if wpid
        remaining = deadline - monotonic
        return nil if remaining <= 0
        sleep([remaining, 0.05].min)
      end
    rescue Errno::ECHILD
      nil
    end

    def terminate(pid)
      begin
        Process.kill('TERM', -pid)
      rescue StandardError
        nil
      end
      sleep(0.1)
      begin
        Process.kill('KILL', -pid)
      rescue StandardError
        nil
      end
      begin
        Process.waitpid(pid, Process::WNOHANG)
      rescue StandardError
        nil
      end
    end

    def close_quietly(io)
      io.close if io && !io.closed?
    rescue StandardError
      nil
    end
  end

  class ActionRunner
    MAX_OUTPUT_BYTES = 256 * 1024
    MAX_RUNS = 10
    VALID_STATES = %w[completed canceled duplicate].freeze
    ALLOWED_OPTIONS = %w[teams projects states threshold keep all dry_run confirm].freeze
    RUNNER_ALLOWED_OPTIONS = %w[app command replicas confirm force index skip_build].freeze
    RUNNER_COMMANDS = %w[reset up down down-pair].freeze
    MAX_REPLICAS = 20
    ACTIONS = %w[archive runner].freeze
    DEFAULT_TIMEOUT = 900
    RUNNER_TIMEOUT = 1800
    SCRIPT_PATH = File.expand_path('../../script/archive_done_linear_tickets.rb', __dir__)
    RUNNER_BIN = File.expand_path('../bin/ci-runner', __dir__)
    APPS_DIR = File.expand_path('../apps', __dir__)
    REPO_ROOT = File.expand_path('../..', __dir__)

    class InvalidOption < StandardError; end

    attr_reader :script_path

    def initialize(options = {})
      @script_path = options.fetch(:script_path, SCRIPT_PATH)
      @runner_bin = options.fetch(:runner_bin, RUNNER_BIN)
      @apps_dir = options.fetch(:apps_dir, APPS_DIR)
      @repo_root = options.fetch(:repo_root, REPO_ROOT)
      @ruby_bin = options.fetch(:ruby_bin, RbConfig.ruby)
      @env = options.fetch(:env, ENV)
      @clock = options.fetch(:clock, -> { Time.now.utc })
      @executor = options.fetch(:executor, StreamingExecutor.new)
      @timeout = options.fetch(:timeout, DEFAULT_TIMEOUT)
      @runner_timeout = options.fetch(:runner_timeout, RUNNER_TIMEOUT)
      @mutex = Mutex.new
      @runs = []
      @active = {}
      @active_handles = {}
      @next_id = 0
    end

    def action_names
      ACTIONS
    end

    # Validates raw dashboard options and returns the argv to execute. Exposed
    # separately from `start` so option handling is unit-testable without
    # spawning anything. Defaults to the archive action for compatibility.
    def build_plan(raw_options, action = 'archive')
      action = action.to_s
      data = raw_options.is_a?(Hash) ? raw_options : nil
      raise InvalidOption, 'request body must be a JSON object' unless data
      data = data.each_with_object({}) { |(key, value), out| out[key.to_s] = value }

      case action
      when 'archive' then build_archive_plan(data)
      when 'runner' then build_runner_plan(data)
      else raise InvalidOption, "unknown action #{action.inspect}"
      end
    rescue InvalidOption => e
      { ok: false, error: e.message }
    end

    def start(raw_options, action = 'archive')
      action = action.to_s
      plan = build_plan(raw_options, action)
      return { ok: false, error: plan[:error], status: 400 } unless plan[:ok]

      @mutex.synchronize do
        key = plan[:concurrency_key]
        if @active.key?(key)
          message =
            if action == 'archive'
              'an archive run is already in progress'
            else
              "a #{action} action is already in progress for #{key.split(':', 2).last}"
            end
          return { ok: false, error: message, status: 409 }
        end

        @next_id += 1
        now = @clock.call
        run = {
          'id' => @next_id,
          'action' => action,
          'mode' => plan[:mode],
          'status' => 'running',
          'command' => plan[:command],
          'options' => plan[:options],
          'started_at' => now.utc.iso8601,
          'finished_at' => nil,
          'exit_code' => nil,
          'canceled' => false,
          'timed_out' => false,
          'error' => nil,
          'output' => +'',
          'bytes' => 0,
          'truncated' => false
        }
        handle = RunHandle.new
        @runs.unshift(run)
        trim_runs!(action)
        @active[key] = run
        @active_handles[key] = handle
        env = build_env(plan[:env_overrides])
        secrets = env_secret_values(env)
        argv = plan[:argv]
        timeout = plan[:timeout] || @timeout
        Thread.new do
          result =
            begin
              @executor.call(handle, argv, env, @repo_root,
                             proc { |chunk| append_output(run, chunk, secrets) }, timeout)
            rescue StandardError => e
              { exit_code: nil, canceled: false, timed_out: false, error: "#{e.class}: #{e.message}" }
            end
          finish_run(run, result, secrets)
        end
        deep_copy(run)
      end
    end

    def summary(action = 'archive')
      action = action.to_s
      @mutex.synchronize do
        action_runs = @runs.select { |item| item['action'] == action }
        active = @active.values.select { |item| item['action'] == action }
        {
          'action' => action,
          'script' => summary_script(action),
          'running' => !active.empty?,
          'current_run_id' => active.first ? active.first['id'] : nil,
          'runs' => action_runs.map { |run| summary_of(run) }
        }
      end
    end

    def run_detail(id, action = nil)
      @mutex.synchronize do
        run = @runs.find { |item| item['id'].to_s == id.to_s }
        return nil if run.nil?
        return nil if action && run['action'] != action.to_s
        deep_copy(run)
      end
    end

    def cancel(id, action = nil)
      @mutex.synchronize do
        run = @runs.find { |item| item['id'].to_s == id.to_s }
        return { ok: false, error: 'run not found', status: 404 } unless run
        return { ok: false, error: 'run not found', status: 404 } if action && run['action'] != action.to_s
        key = active_key_for(run)
        return { ok: false, error: 'run is not active', status: 409, run: deep_copy(run) } unless key
        handle = @active_handles[key]
        if handle
          handle.cancel_requested = true
          if handle.pid
            begin
              Process.kill('TERM', -handle.pid)
            rescue StandardError
              nil
            end
          end
        end
        { ok: true, run: deep_copy(run) }
      end
    end

    private

    def summary_script(action)
      return 'script/archive_done_linear_tickets.rb' if action == 'archive'
      return 'ci-runner/bin/ci-runner' if action == 'runner'
      nil
    end

    def active_key_for(run)
      @active.each do |key, active_run|
        return key if active_run.equal?(run)
      end
      nil
    end

    def trim_runs!(action)
      active_ids = @active.values.map { |run| run['id'] }
      action_runs = @runs.select { |item| item['action'] == action }
      keep = action_runs.first(MAX_RUNS).map { |item| item['id'] }
      active_ids.each do |id|
        keep << id unless keep.include?(id)
      end
      @runs = @runs.select { |item| item['action'] != action || keep.include?(item['id']) }
    end

    def build_archive_plan(data)
      unknown = data.keys - ALLOWED_OPTIONS
      raise InvalidOption, "unknown option(s): #{unknown.join(', ')}" unless unknown.empty?

      teams = normalize_list(data['teams'], 'teams').map(&:upcase).uniq
      teams.each do |team|
        unless team =~ /\A[A-Z0-9]+\z/
          raise InvalidOption, "invalid team key #{team.inspect} (letters and digits only)"
        end
      end
      projects = normalize_list(data['projects'], 'projects').uniq
      projects.each do |project|
        if project.length > 200 || project =~ /[\x00-\x1f]/ || project.start_with?('-')
          raise InvalidOption, "invalid project #{project.inspect}"
        end
      end
      states = normalize_states(data)
      threshold = normalize_int(data['threshold'], 50, 'threshold')
      keep = normalize_int(data['keep'], 5, 'keep')
      all = data['all'] == true
      dry_run = data['dry_run'] == true
      confirm = data['confirm'] == true
      unless dry_run || confirm
        raise InvalidOption, 'confirm=true is required to archive tickets (run a dry run preview first)'
      end

      argv = [@ruby_bin, @script_path]
      teams.each { |team| argv << '--team' << team }
      projects.each { |project| argv << '--project' << project }
      states.each { |state| argv << '--state' << state }
      argv << '--all' if all
      unless all
        argv << '--threshold' << threshold.to_s
        argv << '--keep' << keep.to_s
      end
      argv << '--dry-run' if dry_run
      # Confirming a whole-workspace --all is the dashboard's explicit opt-in;
      # pass --yes only after confirmation so the script's own guard stays intact.
      argv << '--yes' if !dry_run && all && teams.empty? && projects.empty?

      normalized = {
        'teams' => teams,
        'projects' => projects,
        'states' => states,
        'threshold' => threshold,
        'keep' => keep,
        'all' => all,
        'dry_run' => dry_run,
        'confirm' => confirm
      }
      {
        ok: true,
        action: 'archive',
        argv: argv,
        options: normalized,
        command: display_command(argv),
        mode: dry_run ? 'dry-run' : 'archive',
        concurrency_key: 'archive',
        timeout: @timeout
      }
    end

    def build_runner_plan(data)
      unknown = data.keys - RUNNER_ALLOWED_OPTIONS
      raise InvalidOption, "unknown option(s): #{unknown.join(', ')}" unless unknown.empty?

      app = data['app'].to_s.strip
      raise InvalidOption, 'app is required' if app.empty?
      unless app =~ /\A[a-z0-9][a-z0-9_-]*\z/
        raise InvalidOption, "invalid app #{app.inspect} (lowercase letters, digits, hyphens, underscores)"
      end
      unless app_configured?(app)
        raise InvalidOption, "unknown app #{app.inspect} (no ci-runner/apps/#{app}.env)"
      end

      command = data['command'].to_s.strip.downcase
      unless RUNNER_COMMANDS.include?(command)
        raise InvalidOption, "command must be one of: #{RUNNER_COMMANDS.join(', ')}"
      end

      replicas = nil
      if command == 'reset' || command == 'up'
        replicas = normalize_replicas(data['replicas'])
      elsif !blank?(data['replicas'])
        raise InvalidOption, 'replicas is only valid for reset and up'
      end
      if command == 'down-pair'
        pair_index = normalize_pair_index(data['index'])
      elsif !blank?(data['index'])
        raise InvalidOption, 'index is only valid for down-pair'
      end
      skip_build = data['skip_build'] == true
      if skip_build && command != 'up'
        raise InvalidOption, 'skip_build is only valid for up'
      end

      confirm = data['confirm'] == true
      force = data['force'] == true
      unless confirm
        raise InvalidOption, 'confirm=true is required to run a runner action'
      end

      argv = [@runner_bin, app, command]
      display_argv = ['bin/ci-runner', app, command]
      if replicas
        argv << replicas.to_s
        display_argv << replicas.to_s
      end
      if pair_index
        argv << pair_index.to_s
        display_argv << pair_index.to_s
      end

      normalized = {
        'app' => app,
        'command' => command,
        'replicas' => replicas,
        'confirm' => confirm,
        'force' => force
      }
      normalized['index'] = pair_index if pair_index
      normalized['skip_build'] = true if skip_build
      {
        ok: true,
        action: 'runner',
        argv: argv,
        options: normalized,
        env_overrides: skip_build ? { 'SKIP_IMAGE_BUILD' => '1' } : nil,
        command: display_command(display_argv),
        mode: "runner-#{command}",
        concurrency_key: "runner:#{app}",
        timeout: @runner_timeout
      }
    end

    def app_configured?(app)
      File.file?(File.join(@apps_dir, "#{app}.env"))
    end

    def blank?(value)
      value.nil? || value.to_s.strip.empty?
    end

    def normalize_list(value, name)
      case value
      when nil
        []
      when Array
        value.map { |item| item.to_s.strip }.reject(&:empty?)
      when String
        value.split(',').map(&:strip).reject(&:empty?)
      else
        raise InvalidOption, "#{name} must be a string or array"
      end
    end

    def normalize_states(data)
      raw = data.key?('states') ? data['states'] : ['completed']
      list =
        case raw
        when Array
          raw.map { |item| item.to_s.strip.downcase }.reject(&:empty?).uniq
        when String
          raw.split(',').map { |item| item.strip.downcase }.reject(&:empty?).uniq
        else
          raise InvalidOption, 'states must be a string or array'
        end
      raise InvalidOption, 'select at least one closed state' if list.empty?
      invalid = list - VALID_STATES
      unless invalid.empty?
        raise InvalidOption, "invalid state(s) #{invalid.join(', ')} (allowed: #{VALID_STATES.join(', ')})"
      end
      list
    end

    def normalize_int(value, default, name)
      return default if value.nil? || value.to_s.strip.empty?
      parsed = Integer(value.to_s.strip, 10)
      raise InvalidOption, "#{name} must be >= 0" if parsed < 0
      raise InvalidOption, "#{name} is too large" if parsed > 1_000_000
      parsed
    rescue ArgumentError
      raise InvalidOption, "#{name} must be an integer"
    end

    def normalize_replicas(value)
      raise InvalidOption, 'replicas is required for reset and up' if blank?(value)
      parsed = Integer(value.to_s.strip, 10)
      raise InvalidOption, 'replicas must be >= 1' if parsed < 1
      raise InvalidOption, "replicas is too large (max #{MAX_REPLICAS})" if parsed > MAX_REPLICAS
      parsed
    rescue ArgumentError
      raise InvalidOption, 'replicas must be an integer'
    end

    def normalize_pair_index(value)
      raise InvalidOption, 'index is required for down-pair' if blank?(value)
      parsed = Integer(value.to_s.strip, 10)
      raise InvalidOption, 'index must be >= 1' if parsed < 1
      raise InvalidOption, "index is too large (max #{MAX_REPLICAS})" if parsed > MAX_REPLICAS
      parsed
    rescue ArgumentError
      raise InvalidOption, 'index must be an integer'
    end

    def display_command(argv)
      argv.map do |arg|
        if arg =~ /\A[A-Za-z0-9_.,\/:=+@%\-]+\z/
          arg
        else
          "'#{arg.gsub("'", "'\\''")}'"
        end
      end.join(' ')
    end

    def build_env(overrides = nil)
      env = {}
      @env.each { |key, value| env[key.to_s] = value.to_s }
      (overrides || {}).each { |key, value| env[key.to_s] = value.to_s }
      if env['SHELL'].to_s.strip.empty? && File.executable?('/bin/zsh')
        env['SHELL'] = '/bin/zsh'
      end
      env
    end

    def env_secret_values(env)
      values = []
      %w[LINEAR_API_KEY GITHUB_PAT].each do |key|
        value = env[key].to_s
        values << value unless value.strip.empty?
      end
      values
    end

    def redact(text, secrets)
      value = text.to_s
      secrets.each do |secret|
        next if secret.nil? || secret.empty?
        value = value.gsub(secret, '[REDACTED]')
      end
      value
    end

    def append_output(run, chunk, secrets)
      text = chunk.to_s.dup
      text.force_encoding('UTF-8')
      text = text.scrub('?')
      text = redact(text, secrets)
      @mutex.synchronize do
        run['output'] << text
        if run['output'].bytesize > MAX_OUTPUT_BYTES
          total = run['output'].bytesize
          tail = run['output'].byteslice(total - MAX_OUTPUT_BYTES, MAX_OUTPUT_BYTES)
          tail = tail.force_encoding('UTF-8').scrub('?')
          newline = tail.index("\n")
          tail = tail[(newline + 1)..-1] if newline && newline < 4096
          run['output'] = tail
          run['truncated'] = true
        end
        run['bytes'] = run['output'].bytesize
      end
    end

    def finish_run(run, result, secrets)
      @mutex.synchronize do
        run['finished_at'] = @clock.call.utc.iso8601
        run['exit_code'] = result[:exit_code]
        run['canceled'] = result[:canceled] == true
        run['timed_out'] = result[:timed_out] == true
        if run['canceled']
          run['status'] = 'canceled'
          run['error'] = redact(result[:error], secrets) if result[:error]
        elsif result[:timed_out]
          run['status'] = 'failed'
          run['error'] = redact(result[:error] || 'timed out', secrets)
        elsif result[:error]
          run['status'] = 'failed'
          run['error'] = redact(result[:error], secrets)
        elsif result[:exit_code] == 0
          run['status'] = 'succeeded'
        else
          run['status'] = 'failed'
          run['error'] = "exited with status #{result[:exit_code].inspect}"
        end
        key = active_key_for(run)
        if key
          @active.delete(key)
          @active_handles.delete(key)
        end
      end
    end

    def summary_of(run)
      {
        'id' => run['id'],
        'action' => run['action'],
        'mode' => run['mode'],
        'status' => run['status'],
        'command' => run['command'],
        'options' => run['options'],
        'started_at' => run['started_at'],
        'finished_at' => run['finished_at'],
        'exit_code' => run['exit_code'],
        'canceled' => run['canceled'],
        'timed_out' => run['timed_out'],
        'error' => run['error'],
        'bytes' => run['bytes'],
        'truncated' => run['truncated']
      }
    end

    def deep_copy(run)
      JSON.parse(JSON.generate(run))
    end
  end
end
