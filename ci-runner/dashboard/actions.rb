# frozen_string_literal: true

# Runs maintenance/archive scripts on behalf of the local dashboard.
# Currently exposes the shared Linear ticket archiver
# (script/archive_done_linear_tickets.rb) with validated, argv-only options,
# background execution, live captured output, and cancellation.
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
    DEFAULT_TIMEOUT = 900
    SCRIPT_PATH = File.expand_path('../../script/archive_done_linear_tickets.rb', __dir__)
    REPO_ROOT = File.expand_path('../..', __dir__)

    class InvalidOption < StandardError; end

    attr_reader :script_path

    def initialize(options = {})
      @script_path = options.fetch(:script_path, SCRIPT_PATH)
      @repo_root = options.fetch(:repo_root, REPO_ROOT)
      @ruby_bin = options.fetch(:ruby_bin, RbConfig.ruby)
      @env = options.fetch(:env, ENV)
      @clock = options.fetch(:clock, -> { Time.now.utc })
      @executor = options.fetch(:executor, StreamingExecutor.new)
      @timeout = options.fetch(:timeout, DEFAULT_TIMEOUT)
      @mutex = Mutex.new
      @runs = []
      @active = nil
      @active_handle = nil
      @next_id = 0
      @secrets = []
    end

    # Validates raw dashboard options and returns the argv to execute. Exposed
    # separately from `start` so option handling is unit-testable without
    # spawning anything.
    def build_plan(raw_options)
      data = raw_options.is_a?(Hash) ? raw_options : nil
      raise InvalidOption, 'request body must be a JSON object' unless data
      data = data.each_with_object({}) { |(key, value), out| out[key.to_s] = value }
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
      { ok: true, argv: argv, options: normalized, command: display_command(argv) }
    rescue InvalidOption => e
      { ok: false, error: e.message }
    end

    def start(raw_options)
      plan = build_plan(raw_options)
      return { ok: false, error: plan[:error], status: 400 } unless plan[:ok]

      @mutex.synchronize do
        if @active
          return { ok: false, error: 'an archive run is already in progress', status: 409 }
        end
        @next_id += 1
        now = @clock.call
        run = {
          'id' => @next_id,
          'mode' => plan[:options]['dry_run'] ? 'dry-run' : 'archive',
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
        @runs = @runs.first(MAX_RUNS)
        @active = run
        @active_handle = handle
        env = build_env
        @secrets = env_secret_values(env)
        argv = plan[:argv]
        Thread.new do
          result =
            begin
              @executor.call(handle, argv, env, @repo_root,
                             proc { |chunk| append_output(run, chunk) }, @timeout)
            rescue StandardError => e
              { exit_code: nil, canceled: false, timed_out: false, error: "#{e.class}: #{e.message}" }
            end
          finish_run(run, result)
        end
        deep_copy(run)
      end
    end

    def summary
      @mutex.synchronize do
        {
          'script' => 'script/archive_done_linear_tickets.rb',
          'running' => !@active.nil?,
          'current_run_id' => @active ? @active['id'] : nil,
          'runs' => @runs.map { |run| summary_of(run) }
        }
      end
    end

    def run_detail(id)
      @mutex.synchronize do
        run = @runs.find { |item| item['id'].to_s == id.to_s }
        run ? deep_copy(run) : nil
      end
    end

    def cancel(id)
      @mutex.synchronize do
        run = @runs.find { |item| item['id'].to_s == id.to_s }
        return { ok: false, error: 'run not found', status: 404 } unless run
        return { ok: false, error: 'run is not active', status: 409, run: deep_copy(run) } unless @active.equal?(run)
        handle = @active_handle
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

    def display_command(argv)
      argv.map do |arg|
        if arg =~ /\A[A-Za-z0-9_.,\/:=+@%\-]+\z/
          arg
        else
          "'#{arg.gsub("'", "'\\''")}'"
        end
      end.join(' ')
    end

    def build_env
      env = {}
      @env.each { |key, value| env[key.to_s] = value.to_s }
      if env['SHELL'].to_s.strip.empty? && File.executable?('/bin/zsh')
        env['SHELL'] = '/bin/zsh'
      end
      env
    end

    def env_secret_values(env)
      values = []
      key = env['LINEAR_API_KEY'].to_s
      values << key unless key.strip.empty?
      values
    end

    def redact(text)
      value = text.to_s
      @secrets.each do |secret|
        next if secret.nil? || secret.empty?
        value = value.gsub(secret, '[REDACTED]')
      end
      value
    end

    def append_output(run, chunk)
      text = chunk.to_s.dup
      text.force_encoding('UTF-8')
      text = text.scrub('?')
      text = redact(text)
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

    def finish_run(run, result)
      @mutex.synchronize do
        run['finished_at'] = @clock.call.utc.iso8601
        run['exit_code'] = result[:exit_code]
        run['canceled'] = result[:canceled] == true
        run['timed_out'] = result[:timed_out] == true
        if run['canceled']
          run['status'] = 'canceled'
          run['error'] = redact(result[:error]) if result[:error]
        elsif result[:timed_out]
          run['status'] = 'failed'
          run['error'] = redact(result[:error] || 'timed out')
        elsif result[:error]
          run['status'] = 'failed'
          run['error'] = redact(result[:error])
        elsif result[:exit_code] == 0
          run['status'] = 'succeeded'
        else
          run['status'] = 'failed'
          run['error'] = "exited with status #{result[:exit_code].inspect}"
        end
        if @active.equal?(run)
          @active = nil
          @active_handle = nil
        end
      end
    end

    def summary_of(run)
      {
        'id' => run['id'],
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
