# frozen_string_literal: true

# Collects the current status of the shared self-hosted CI runner pairs:
# Docker containers, runner lifecycle logs, GitHub registrations/jobs, and
# live resource usage. Pure Ruby stdlib; every external command goes through
# an injectable CommandRunner seam so unit tests need no Docker or network.
#
# Ruby 2.6 syntax floor: macOS's /usr/bin/ruby is 2.6.10 and non-interactive
# shells get it. Do not use 3.x-only syntax in this file.

require 'json'
require 'open3'
require 'time'

module RunnerDashboard
  class CommandResult
    attr_reader :stdout, :stderr, :success, :error

    def initialize(stdout, stderr, success, error = nil)
      @stdout = stdout.to_s
      @stderr = stderr.to_s
      @success = success
      @error = error
    end

    def ok?
      @success
    end
  end

  # Runs an argv array without a shell, with a hard timeout. On timeout the
  # child's process group is killed so a hung docker/gh call cannot wedge the
  # poller or leak orphan processes.
  class CommandRunner
    def call(argv, timeout = 10)
      out_r, out_w = IO.pipe
      err_r, err_w = IO.pipe
      pid = nil
      begin
        pid = Process.spawn(*argv, in: File::NULL, out: out_w, err: err_w, pgroup: true)
        out_w.close
        err_w.close
        deadline = monotonic + timeout
        out = +''
        err = +''
        open_ios = [out_r, err_r]
        until open_ios.empty?
          remaining = deadline - monotonic
          if remaining <= 0
            terminate(pid)
            return CommandResult.new(out, err, false, "#{argv[0]} timed out after #{timeout}s")
          end
          ready = IO.select(open_ios, nil, nil, remaining)
          if ready.nil?
            terminate(pid)
            return CommandResult.new(out, err, false, "#{argv[0]} timed out after #{timeout}s")
          end
          ready[0].each do |io|
            begin
              chunk = io.read_nonblock(65_536)
              if io.equal?(out_r)
                out << chunk
              else
                err << chunk
              end
            rescue IO::WaitReadable
              nil
            rescue EOFError
              open_ios.delete(io)
            end
          end
        end
        status = wait_for(pid, deadline)
        if status.nil?
          terminate(pid)
          return CommandResult.new(out, err, false, "#{argv[0]} timed out after #{timeout}s")
        end
        CommandResult.new(out, err, status.success?, nil)
      rescue Errno::ENOENT
        CommandResult.new('', '', false, "#{argv[0]} not found")
      rescue StandardError => e
        CommandResult.new('', '', false, "#{argv[0]} failed: #{e.class}: #{e.message}")
      ensure
        close_quietly(out_r)
        close_quietly(out_w)
        close_quietly(err_r)
        close_quietly(err_w)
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

  # Parses the runner's own lifecycle log (the same signals entrypoint.sh's
  # runner_state() uses) into idle / busy / disconnected / starting.
  module LogLifecycle
    SIGNIFICANT = /Listening for Jobs|Running job:|completed with result:|Retrying until reconnected|listener exit with retryable error|Registration .* was not found/
    TIMESTAMPED = /\A(\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}Z?):\s*(.*)\z/

    def self.parse(log_text, worker_running)
      lines = log_text.to_s.lines.map { |l| l.rstrip }
      last_line = lines.reverse.find { |l| l =~ SIGNIFICANT }
      job_line = lines.reverse.find { |l| l =~ /Running job:/ }
      current_job = job_line && job_line[/Running job:\s*(.+)\z/, 1]
      state =
        if worker_running || (last_line && last_line.include?('Running job:'))
          'busy'
        elsif last_line && disconnected_line?(last_line)
          'disconnected'
        elsif last_line
          'idle'
        else
          'starting'
        end
      event_at = nil
      event_text = last_line
      if last_line && (m = last_line.match(TIMESTAMPED))
        event_at = parse_time(m[1])
        event_text = m[2]
      end
      {
        'state' => state,
        'last_event' => event_text,
        'last_event_at' => event_at ? event_at.utc.iso8601 : nil,
        'current_job' => current_job ? current_job.strip : nil,
        'worker_running' => worker_running
      }
    end

    def self.disconnected_line?(line)
      line.include?('Retrying until reconnected') ||
        line.include?('listener exit with retryable error') ||
        line =~ /Registration .* was not found/
    end

    def self.parse_time(value)
      return nil if value.nil? || value.strip.empty?
      Time.iso8601(value.strip.sub(' ', 'T'))
    rescue ArgumentError
      nil
    end
  end

  class Collector
    APP_CONFIG_KEYS = %w[REPO_OWNER REPO_NAME STACK RUNNER_LABELS RUNNER_NAME CI_RUNNER_REPLICAS
                         CI_RUNNER_MIN CI_RUNNER_MAX].freeze
    AUTOSCALE_MAX_REPLICAS = 20
    GENERIC_RUNNER_LABELS = %w[self-hosted linux macos windows x64 x86 arm arm64].freeze
    PAIR_PROJECT = /\A(.+)-runner-(\d+)\z/
    RUNNER_EXEC_SCRIPT = <<~'SH'
      if pgrep -f 'Runner\.Worker' >/dev/null 2>&1; then echo WORKER=1; else echo WORKER=0; fi
      if [ -f /home/runner/_run.log ]; then tail -n 40 /home/runner/_run.log; fi
    SH
    LOG_EXEC_SCRIPT = <<~'SH'
      d=/home/runner/_diag/pages
      [ -d "$d" ] || exit 0
      ( find "$d" -maxdepth 1 -type f -name '*.log' -printf '%T@ %p\n' 2>/dev/null | sort -n | cut -d' ' -f2- | while IFS= read -r f; do cat "$f"; done ) | tail -c 1048576
    SH
    MAX_LOG_BYTES = 256 * 1024

    def initialize(options = {})
      @apps_dir = options.fetch(:apps_dir, default_apps_dir)
      @runner = options.fetch(:runner, CommandRunner.new)
      @clock = options.fetch(:clock, -> { Time.now.utc })
      @docker_bin = options.fetch(:docker_bin, 'docker')
      @gh_bin = options.fetch(:gh_bin, 'gh')
      @curl_bin = options.fetch(:curl_bin, 'curl')
      @env = options.fetch(:env, ENV)
      @gh_unavailable = false
      @gh_unavailable_reason = nil
      @latest_jobs_cache = {}
    end

    def collect
      @secrets = []
      @gh_unavailable = false
      @gh_unavailable_reason = nil
      now = @clock.call
      errors = []
      alerts = []

      apps = discover_apps
      containers_result = inspect_container_map(errors)
      pair_projects = containers_result[:pairs]
      unknown_projects = containers_result[:unknown]

      all_container_names = pair_projects.values.flatten
                                       .flat_map { |services| services.values.map { |c| c['name'] } }
      stats = collect_stats(all_container_names, errors)

      built_apps = apps.map do |app|
        collect_app(app, pair_projects, stats, alerts, errors)
      end

      unknown_projects.each do |project, _services|
        alerts << alert('warning', nil, nil, 'unknown_pair',
                        "Docker compose project #{project} looks like a runner pair but has no ci-runner/apps/<app>.env")
      end

      add_queue_alerts(built_apps, alerts)
      apply_health(built_apps, alerts)
      summary = build_summary(built_apps, alerts)
      {
        'generated_at' => now.utc.iso8601,
        'summary' => summary,
        'alerts' => sort_alerts(alerts),
        'errors' => errors,
        'apps' => built_apps,
        'unknown_pairs' => unknown_projects.keys.sort
      }
    end

    # Fetches the log output for one GitHub Actions job.
    #
    # While the job is active, the runner container writes masked web-console
    # log pages under /home/runner/_diag/pages; those give live output without
    # waiting for GitHub. Once the job is no longer active (or the local read
    # fails), fall back to the GitHub Actions job-logs API via `gh api`.
    def job_log(app_name, job_id, snapshot = nil)
      @secrets ||= []
      job_id_s = job_id.to_s
      result = {
        'app' => app_name,
        'job_id' => job_id_s,
        'job' => nil,
        'state' => 'unknown',
        'source' => nil,
        'available' => false,
        'content' => '',
        'bytes' => 0,
        'total_bytes' => 0,
        'truncated' => false,
        'fetched_at' => now_time.utc.iso8601,
        'error' => nil
      }
      app_cfg = discover_apps.find { |app| app['app'] == app_name }
      unless app_cfg
        result['error'] = "unknown app #{app_name}"
        return result
      end
      app_snap = snapshot && (snapshot['apps'] || []).find { |app| app['app'] == app_name }
      active_job = app_snap && (app_snap['active_jobs'] || []).find { |job| job['id'].to_s == job_id_s }
      result['job'] = job_summary(active_job) if active_job
      result['state'] = active_job ? 'running' : 'completed'

      content = nil
      local_error = nil
      local_empty = false
      if active_job
        pair = find_pair_for_job(app_snap, active_job, job_id_s)
        runner = pair && pair['containers'] && pair['containers']['runner']
        if runner && runner['state'] == 'running'
          local = @runner.call([@docker_bin, 'exec', runner['name'], 'sh', '-c', LOG_EXEC_SCRIPT], 12)
          if local.ok?
            raw = normalize_log_text(local.stdout)
            if raw.strip.empty?
              local_empty = true
            else
              content = raw
              result['source'] = 'runner-log'
            end
          else
            local_error = safe_error(local.error || local.stderr)
          end
        end
      end

      if content.nil? && !local_empty
        github = fetch_github_job_log(app_cfg, job_id_s)
        if github[:ok]
          content = github[:content]
          result['source'] ||= 'github'
        else
          result['error'] = local_error || github[:error]
        end
      end

      if content
        trimmed, truncated, total_bytes = truncate_log(redact(content))
        result['content'] = trimmed
        result['bytes'] = trimmed.bytesize
        result['total_bytes'] = total_bytes
        result['truncated'] = truncated
        result['available'] = !trimmed.empty?
        result['error'] = nil if result['available']
      elsif local_empty
        result['error'] = 'waiting for log output from the runner'
      elsif result['error'].nil?
        result['error'] = local_error || 'log output unavailable'
      end
      result
    rescue StandardError => e
      result ||= { 'app' => app_name, 'job_id' => job_id.to_s, 'available' => false }
      result['error'] = safe_error("#{e.class}: #{e.message}")
      result
    end

    private

    def default_apps_dir
      File.expand_path('../apps', __dir__)
    end

    def now_time
      @clock.call
    end

    def redact(text)
      value = text.to_s
      @secrets.each do |secret|
        next if secret.nil? || secret.empty?
        value = value.gsub(secret, '[REDACTED]')
      end
      value
    end

    def safe_error(text)
      redact(text.to_s.strip)[0, 400]
    end

    def job_summary(job)
      return nil unless job
      keys = %w[id name workflow head_branch run_number run_id html_url runner_name started_at labels]
      summary = {}
      keys.each { |key| summary[key] = job[key] if job.key?(key) }
      summary
    end

    def find_pair_for_job(app_snap, active_job, job_id)
      pairs = app_snap ? (app_snap['pairs'] || []) : []
      pairs.find { |pair| pair['runner_name'] == active_job['runner_name'] } ||
        pairs.find do |pair|
          pair['current_job'] && pair['current_job']['id'].to_s == job_id
        end
    end

    def fetch_github_job_log(app_cfg, job_id)
      owner = app_cfg['repo_owner']
      repo = app_cfg['repo_name']
      slug = app_cfg['repo']
      path = "/repos/#{owner}/#{repo}/actions/jobs/#{job_id}/logs"
      gh_error = nil
      unless @gh_unavailable
        res = @runner.call([@gh_bin, 'api', path], 25)
        if res.ok?
          body = normalize_log_text(res.stdout)
          return { ok: true, content: body } if !body.strip.empty? && !blob_not_found?(body)
          gh_error = "job logs not available yet for #{slug}"
        else
          err = res.error || res.stderr
          if gh_unavailable_error?(err)
            @gh_unavailable = true
            @gh_unavailable_reason = safe_error(err.to_s.lines.first.to_s.strip)
          end
          gh_error = github_log_error_message(err, slug)
        end
      end

      pat = app_cfg['_pat']
      if !pat.nil? && !pat.empty?
        res = @runner.call(
          [@curl_bin, '-sSL', '-w', "\n%{http_code}", '-H', "Authorization: Bearer #{pat}",
           '-H', 'Accept: application/vnd.github+json',
           '-H', 'X-GitHub-Api-Version: 2022-11-28',
           "https://api.github.com#{path}"],
          25
        )
        unless res.ok?
          return { ok: false, error: "GitHub job logs unreachable for #{slug} (#{safe_error(res.error || res.stderr)})" }
        end
        lines = res.stdout.lines
        code = lines.last ? lines.last.strip : ''
        body = normalize_log_text(lines[0...-1].join)
        if code =~ /\A2\d\d\z/ && !body.strip.empty? && !blob_not_found?(body)
          return { ok: true, content: body }
        end
        return { ok: false, error: "GitHub job logs 401 for #{slug} — token invalid or expired" } if code == '401'
        return { ok: false, error: "GitHub job logs 403 for #{slug} — token lacks Actions read" } if code == '403'
        return { ok: false, error: "job logs not available yet for #{slug}" } if code == '404' || code =~ /\A2\d\d\z/
        return { ok: false, error: "GitHub job logs HTTP #{code.empty? ? 'no status' : code} for #{slug}" }
      end

      { ok: false, error: gh_error || "gh unavailable: #{@gh_unavailable_reason || 'not found'}; per-app PAT cannot read job logs" }
    end

    def github_log_error_message(err, slug)
      text = safe_error(err.to_s.lines.first.to_s.strip)
      text = 'gh api job logs failed' if text.empty?
      "#{text} (job logs for #{slug})"
    end

    def normalize_log_text(raw)
      text = raw.to_s.dup
      text.force_encoding('UTF-8')
      text = text.scrub('?')
      text.delete_prefix("\uFEFF")
    end

    def blob_not_found?(text)
      text.include?('<Code>BlobNotFound</Code>') ||
        (text.lstrip.start_with?('<?xml') && text.include?('BlobNotFound'))
    end

    def truncate_log(text)
      total = text.bytesize
      return [text, false, total] if total <= MAX_LOG_BYTES

      tail = text.byteslice(total - MAX_LOG_BYTES, MAX_LOG_BYTES)
      tail = tail.force_encoding('UTF-8').scrub('?')
      first_newline = tail.index("\n")
      tail = tail[(first_newline + 1)..-1] if first_newline && first_newline < 4096
      [tail, true, total]
    end

    def discover_apps
      paths = Dir.glob(File.join(@apps_dir, '*.env')).reject do |path|
        base = File.basename(path)
        base == 'secret.env.example' || base.end_with?('.secret.env')
      end.sort
      paths.map do |path|
        app = File.basename(path, '.env')
        config = parse_env_file(path)
        secret_path = File.join(@apps_dir, "#{app}.secret.env")
        secret = File.exist?(secret_path) ? parse_env_file(secret_path) : {}
        pat = secret['GITHUB_PAT'].to_s.strip
        env_pat = @env['GITHUB_PAT'].to_s.strip
        pat = env_pat if pat.empty? && !env_pat.empty?
        @secrets << pat unless pat.empty?
        owner = config['REPO_OWNER'].to_s
        repo = config['REPO_NAME'].to_s
        prefix = config['RUNNER_NAME'].to_s
        prefix = "#{app}-runner" if prefix.empty?
        labels = config['RUNNER_LABELS'].to_s.split(',').map(&:strip).reject(&:empty?)
        {
          'app' => app,
          'repo_owner' => owner,
          'repo_name' => repo,
          'repo' => "#{owner}/#{repo}",
          'stack' => config['STACK'].to_s,
          'labels' => labels,
          'runner_prefix' => prefix,
          'configured' => File.exist?(secret_path) || !env_pat.empty?,
          'autoscale' => parse_autoscale_config(config),
          '_pat' => pat,
          '_config' => config
        }
      end
    end

    def parse_autoscale_config(config)
      min_raw = config['CI_RUNNER_MIN'].to_s.strip
      max_raw = config['CI_RUNNER_MAX'].to_s.strip
      if max_raw.empty?
        if min_raw.empty?
          return { 'enabled' => false, 'min' => nil, 'max' => nil, 'error' => nil }
        end
        return invalid_autoscale('CI_RUNNER_MIN set without CI_RUNNER_MAX')
      end
      min = min_raw.empty? ? 1 : parse_integer(min_raw)
      max = parse_integer(max_raw)
      return invalid_autoscale('CI_RUNNER_MIN must be an integer') if min.nil?
      return invalid_autoscale('CI_RUNNER_MAX must be an integer') if max.nil?
      return invalid_autoscale('CI_RUNNER_MIN must be >= 1') if min < 1
      return invalid_autoscale('CI_RUNNER_MAX must be >= 1') if max < 1
      if max > AUTOSCALE_MAX_REPLICAS
        return invalid_autoscale("CI_RUNNER_MAX must be <= #{AUTOSCALE_MAX_REPLICAS}")
      end
      return invalid_autoscale('CI_RUNNER_MIN must be <= CI_RUNNER_MAX') if min > max
      { 'enabled' => true, 'min' => min, 'max' => max, 'error' => nil }
    end

    def invalid_autoscale(message)
      { 'enabled' => false, 'min' => nil, 'max' => nil, 'error' => message }
    end

    def parse_integer(value)
      Integer(value.to_s.strip, 10)
    rescue ArgumentError, TypeError
      nil
    end

    def parse_env_file(path)
      result = {}
      File.readlines(path, encoding: 'UTF-8').each do |line|
        s = line.strip
        next if s.empty? || s.start_with?('#')
        s = s.sub(/\s+#.*\z/, '')
        next unless s.include?('=')
        key, value = s.split('=', 2)
        key = key.strip
        next if key.empty? || key !~ /\A[A-Za-z_][A-Za-z0-9_]*\z/
        value = value.strip
        if value.length >= 2 &&
           ((value.start_with?('"') && value.end_with?('"')) ||
            (value.start_with?("'") && value.end_with?("'")))
          value = value[1..-2]
        end
        result[key] = value
      end
      result
    rescue StandardError => e
      warn "dashboard: could not read #{path}: #{e.message}" if $stderr
      {}
    end

    def inspect_container_map(errors)
      ids_res = @runner.call([@docker_bin, 'ps', '-aq', '--filter', 'label=com.docker.compose.project'], 10)
      unless ids_res.ok?
        errors << { 'source' => 'docker', 'message' => safe_error(ids_res.error || ids_res.stderr) }
        return { pairs: {}, unknown: {} }
      end
      ids = ids_res.stdout.split(/\s+/).reject(&:empty?)
      return { pairs: {}, unknown: {} } if ids.empty?
      inspect_res = @runner.call([@docker_bin, 'inspect'] + ids, 15)
      unless inspect_res.ok?
        errors << { 'source' => 'docker', 'message' => safe_error(inspect_res.error || inspect_res.stderr) }
        return { pairs: {}, unknown: {} }
      end
      begin
        raw = JSON.parse(inspect_res.stdout)
      rescue JSON::ParserError => e
        errors << { 'source' => 'docker', 'message' => "invalid docker inspect JSON: #{e.message}" }
        return { pairs: {}, unknown: {} }
      end
      known_apps = {}
      Dir.glob(File.join(@apps_dir, '*.env')).each do |path|
        base = File.basename(path)
        next if base == 'secret.env.example' || base.end_with?('.secret.env')
        known_apps[File.basename(path, '.env')] = true
      end
      pairs = {}
      unknown = {}
      raw.each do |entry|
        container = parse_container(entry)
        project = container['project']
        next unless project && project =~ PAIR_PROJECT
        app = Regexp.last_match(1)
        service = container['service'] || container['name']
        if known_apps[app]
          pairs[project] ||= {}
          pairs[project][service] = container
        else
          unknown[project] ||= {}
          unknown[project][service] = container
        end
      end
      { pairs: pairs, unknown: unknown }
    end

    def parse_container(raw)
      name = raw['Name'].to_s.sub(/\A\//, '')
      config = raw['Config'] || {}
      labels = config['Labels'] || {}
      state = raw['State'] || {}
      health = state['Health'] ? state['Health']['Status'] : nil
      started_at = LogLifecycle.parse_time(state['StartedAt'])
      host_config = raw['HostConfig'] || {}
      nano_cpus = host_config['NanoCpus'].to_i
      memory = host_config['Memory'].to_i
      {
        'name' => name,
        'project' => labels['com.docker.compose.project'],
        'service' => labels['com.docker.compose.service'],
        'image' => config['Image'],
        'state' => state['Status'],
        'running' => state['Running'] == true,
        'restarting' => state['Restarting'] == true,
        'health' => health,
        'started_at' => started_at ? started_at.utc.iso8601 : nil,
        'uptime_seconds' => started_at && state['Running'] == true ? [0, (now_time - started_at).to_i].max : nil,
        'restart_count' => raw['RestartCount'].to_i,
        'cpu_limit' => nano_cpus > 0 ? (nano_cpus / 1_000_000_000.0) : nil,
        'memory_limit_bytes' => memory > 0 ? memory : nil
      }
    end

    def collect_stats(container_names, errors)
      names = container_names.compact.uniq
      return {} if names.empty?
      res = @runner.call([@docker_bin, 'stats', '--no-stream', '--format', '{{json .}}'] + names, 15)
      unless res.ok?
        errors << { 'source' => 'docker_stats', 'message' => safe_error(res.error || res.stderr) }
        return {}
      end
      stats = {}
      res.stdout.each_line do |line|
        text = line.strip
        next if text.empty?
        begin
          entry = JSON.parse(text)
        rescue JSON::ParserError
          next
        end
        name = entry['Name'] || entry['Container']
        next unless name
        mem_used, mem_limit = parse_mem_usage(entry['MemUsage'])
        stats[name] = {
          'cpu_percent' => entry['CPUPerc'].to_s.sub('%', '').to_f,
          'mem_bytes' => mem_used,
          'mem_limit_bytes' => mem_limit,
          'mem_percent' => entry['MemPerc'].to_s.sub('%', '').to_f,
          'pids' => entry['PIDs'].to_s.to_i
        }
      end
      stats
    rescue StandardError => e
      errors << { 'source' => 'docker_stats', 'message' => safe_error(e.message) }
      {}
    end

    def parse_mem_usage(value)
      parts = value.to_s.split('/').map(&:strip)
      [parse_size(parts[0]), parse_size(parts[1])]
    end

    def parse_size(value)
      return nil if value.nil? || value.empty?
      m = value.strip.match(/\A([0-9.]+)\s*([A-Za-z]+)?\z/)
      return nil unless m
      number = m[1].to_f
      unit = (m[2] || 'b').downcase
      multiplier =
        case unit
        when 'b', '' then 1
        when 'kb' then 1000
        when 'kib' then 1024
        when 'mb' then 1000**2
        when 'mib' then 1024**2
        when 'gb' then 1000**3
        when 'gib' then 1024**3
        when 'tb' then 1000**4
        when 'tib' then 1024**4
        else 1
        end
      (number * multiplier).to_i
    end

    def collect_app(app, pair_projects, stats, alerts, errors)
      pair_map = {}
      pair_projects.each do |project, services|
        m = project.match(PAIR_PROJECT)
        next unless m && m[1] == app['app']
        pair_map[m[2].to_i] = { 'project' => project, 'services' => services }
      end

      github = { 'runners' => {}, 'reg_ok' => false, 'runs' => nil, 'errors' => {} }
      if app['configured']
        collect_github(app, github, errors)
      end

      pairs = pair_map.keys.sort.map do |index|
        build_pair(app, index, pair_map[index], github, stats, alerts)
      end

      active_jobs = github['runs'] ? github['runs']['active_jobs'] : []
      queued_jobs = github['runs'] ? github['runs']['queued_jobs'] : []
      # `reset N` recreates every pair for the app at N, so its recovery hint
      # must show the app's current pair count, not the individual pair index.
      pairs.each do |pair|
        recovery = pair['recovery']
        recovery['reset'] = "bin/ci-runner #{app['app']} reset #{pairs.length}" if recovery
      end

      # Attach current job details from GitHub (matched by runner name) or fall back to the local log.
      pairs.each do |pair|
        matched = active_jobs.find { |job| job['runner_name'] == pair['runner_name'] }
        if matched
          pair['current_job'] = matched.merge('source' => 'github')
        elsif pair['lifecycle']['state'] == 'busy' && pair['lifecycle']['current_job']
          pair['current_job'] = {
            'name' => pair['lifecycle']['current_job'],
            'source' => 'log'
          }
        end
      end

      if app['configured'] && pairs.empty?
        alerts << alert('warning', app['app'], nil, 'no_pairs_running',
                        "#{app['app']} is configured but has no runner pairs running")
      elsif !app['configured']
        alerts << alert('info', app['app'], nil, 'not_configured',
                        "#{app['app']} has no apps/#{app['app']}.secret.env (stub or not onboarded) — GitHub status skipped")
      end

      if github['errors']['runners']
        alerts << alert('warning', app['app'], nil, 'github_runners_error',
                        "GitHub runner list unavailable for #{app['repo']}: #{github['errors']['runners']}")
      end
      if github['errors']['runs']
        alerts << alert('warning', app['app'], nil, 'github_runs_error',
                        "GitHub active/queued jobs unavailable for #{app['repo']}: #{github['errors']['runs']}")
      end
      autoscale = app['autoscale']
      if autoscale && autoscale['error']
        alerts << alert('warning', app['app'], nil, 'autoscale_config',
                        "#{app['app']} autoscale disabled: #{autoscale['error']}")
      end

      {
        'app' => app['app'],
        'repo' => app['repo'],
        'repo_owner' => app['repo_owner'],
        'repo_name' => app['repo_name'],
        'stack' => app['stack'],
        'labels' => app['labels'],
        'runner_prefix' => app['runner_prefix'],
        'configured' => app['configured'],
        'autoscale' => autoscale,
        'pairs' => pairs,
        'active_jobs' => active_jobs,
        'queued_jobs' => queued_jobs,
        'latest_run' => github['runs'] ? github['runs']['latest_run'] : nil,
        'github_errors' => github['errors']
      }
    end

    def collect_github(app, github, errors)
      owner = app['repo_owner']
      repo = app['repo_name']
      pat = app['_pat']
      runners_path = "/repos/#{owner}/#{repo}/actions/runners?per_page=100"
      status, data = github_get_json(runners_path, pat, "#{owner}/#{repo}")
      if status == :ok
        github['reg_ok'] = true
        (data['runners'] || []).each do |runner|
          name = runner['name'].to_s
          github['runners'][name] = {
            'status' => runner['status'],
            'busy' => runner['busy'] == true,
            'labels' => (runner['labels'] || []).map { |l| l['name'] || l },
            'id' => runner['id']
          }
        end
      else
        msg = safe_error(data)
        github['errors']['runners'] = msg
        errors << { 'source' => "github:runners:#{app['app']}", 'message' => msg }
      end

      runs = fetch_runs(app)
      if runs['error']
        github['errors']['runs'] = safe_error(runs['error'])
        errors << { 'source' => "github:runs:#{app['app']}", 'message' => safe_error(runs['error']) }
      end
      github['runs'] = {
        'active_jobs' => runs['active_jobs'],
        'queued_jobs' => runs['queued_jobs'],
        'latest_run' => runs['latest_run']
      }
    end

    def github_get_json(path, pat, repo_slug)
      unless @gh_unavailable
        res = @runner.call([@gh_bin, 'api', path], 10)
        if res.ok?
          begin
            return [:ok, JSON.parse(res.stdout)]
          rescue JSON::ParserError => e
            return [:error, "invalid JSON from gh api #{path}: #{e.message}"]
          end
        end
        err = res.error || res.stderr
        if gh_unavailable_error?(err)
          @gh_unavailable = true
          @gh_unavailable_reason = safe_error(err.to_s.lines.first.to_s.strip)
        end
        if path.include?('/actions/runners') && pat && !pat.empty?
          return pat_get_json(path, pat, repo_slug)
        end
        return [:error, gh_error_message(path, err)]
      end

      if path.include?('/actions/runners') && pat && !pat.empty?
        return pat_get_json(path, pat, repo_slug)
      end
      [:error, "gh unavailable: #{@gh_unavailable_reason || 'not found'}; per-app PAT cannot read #{path}"]
    end

    def gh_unavailable_error?(err)
      text = err.to_s
      return true if text =~ /\Agh not found\z/
      return true if text =~ /gh auth login|not logged into|authentication required/i
      false
    end

    def gh_error_message(path, err)
      text = safe_error(err.to_s.lines.first.to_s.strip)
      text = 'gh api failed' if text.empty?
      "#{text} (#{path.split('?').first})"
    end

    def pat_get_json(path, pat, repo_slug)
      url = "https://api.github.com#{path}"
      res = @runner.call(
        [@curl_bin, '-sS', '-w', "\n%{http_code}", '-H', "Authorization: Bearer #{pat}",
         '-H', 'Accept: application/vnd.github+json',
         '-H', 'X-GitHub-Api-Version: 2022-11-28', url],
        10
      )
      unless res.ok?
        return [:error, "GitHub API unreachable for #{repo_slug} (#{safe_error(res.error || res.stderr)})"]
      end
      lines = res.stdout.lines
      code = lines.last ? lines.last.strip : ''
      body = lines[0...-1].join
      case code
      when /\A2\d\d\z/
        begin
          [:ok, JSON.parse(body)]
        rescue JSON::ParserError => e
          [:error, "invalid JSON from GitHub API for #{repo_slug}: #{e.message}"]
        end
      when '401'
        [:error, "GitHub API 401 for #{repo_slug} — PAT invalid or expired"]
      when '403'
        [:error, "GitHub API 403 for #{repo_slug} — PAT lacks Administration/Actions read, or rate limited"]
      when '404'
        [:error, "GitHub API 404 for #{repo_slug} — repo not found or PAT cannot see it"]
      else
        [:error, "GitHub API #{code.empty? ? 'no status' : code} for #{repo_slug}"]
      end
    end

    def fetch_runs(app)
      owner = app['repo_owner']
      repo = app['repo_name']
      base = "/repos/#{owner}/#{repo}"
      status, data = github_get_json("#{base}/actions/runs?per_page=20", nil, app['repo'])
      return { 'error' => data, 'active_jobs' => [], 'queued_jobs' => [], 'latest_run' => nil } unless status == :ok
      runs = data['workflow_runs'] || []
      latest = runs.find { |r| r['status'] == 'completed' }
      active_jobs = []
      queued_jobs = []
      job_errors = []
      latest_summary = nil
      if latest
        latest_summary = {
          'id' => latest['id'],
          'name' => latest['name'],
          'status' => latest['status'],
          'conclusion' => latest['conclusion'],
          'head_branch' => latest['head_branch'],
          'run_number' => latest['run_number'],
          'updated_at' => latest['updated_at'],
          'html_url' => latest['html_url'],
          'jobs' => fetch_latest_run_jobs(app, base, latest, job_errors)
        }
      end
      active_runs = runs.reject { |r| r['status'] == 'completed' }.first(10)
      active_runs.each do |run|
        jobs_status, jobs_data = github_get_json(
          "#{base}/actions/runs/#{run['id']}/jobs?per_page=100", nil, app['repo']
        )
        if jobs_status == :error
          job_errors << jobs_data.to_s
          next
        end
        (jobs_data['jobs'] || []).each do |job|
          labels = job['labels'] || []
          next unless job_targets_app?(labels, app['labels'] || [])
          entry = build_job_entry(job, run)
          case job['status']
          when 'in_progress' then active_jobs << entry
          when 'queued', 'waiting', 'pending', 'requested' then queued_jobs << entry
          end
        end
      end
      {
        'error' => job_errors.empty? ? nil : job_errors.uniq.join('; '),
        'active_jobs' => active_jobs,
        'queued_jobs' => queued_jobs,
        'latest_run' => latest_summary
      }
    end

    def fetch_latest_run_jobs(app, base, run, job_errors)
      cache_key = "#{app['app']}:#{run['id']}"
      cached = @latest_jobs_cache[cache_key]
      return cached if cached

      jobs_status, jobs_data = github_get_json(
        "#{base}/actions/runs/#{run['id']}/jobs?per_page=100", nil, app['repo']
      )
      if jobs_status == :error
        job_errors << jobs_data.to_s
        return []
      end
      jobs = (jobs_data['jobs'] || []).reject do |job|
        job['conclusion'] == 'skipped' || job['status'] == 'skipped'
      end.map do |job|
        build_job_entry(job, run)
      end
      @latest_jobs_cache[cache_key] = jobs
      jobs
    end

    # Only count self-hosted jobs this app's runners can actually take: a repo with
    # another self-hosted pool (e.g. `gpu`) must not drive this app's autoscaling.
    def job_targets_app?(job_labels, app_labels)
      labels = job_labels.map { |label| label.to_s.downcase }
      return false unless labels.include?('self-hosted')
      specific = app_labels.map { |label| label.to_s.downcase } - GENERIC_RUNNER_LABELS
      return true if specific.empty?
      (labels & specific).any?
    end

    def build_job_entry(job, run)
      {
        'id' => job['id'],
        'name' => job['name'],
        'status' => job['status'],
        'conclusion' => job['conclusion'],
        'workflow' => run['name'],
        'head_branch' => run['head_branch'],
        'run_number' => run['run_number'],
        'run_id' => run['id'],
        'html_url' => job['html_url'] || run['html_url'],
        'labels' => job['labels'] || [],
        'started_at' => job['started_at'],
        'completed_at' => job['completed_at'],
        'runner_name' => job['runner_name']
      }
    end

    def build_pair(app, index, pair_info, github, stats, alerts)
      services = pair_info['services'] || {}
      runner = services['runner'] || services.values.find { |c| c['name'].include?('-runner-') }
      dind = services['dind'] || services.values.find { |c| c['name'].include?('-dind-') }
      runner_name = "#{app['runner_prefix']}-#{index}"
      lifecycle = read_lifecycle(runner)
      registration =
        if github['reg_ok']
          found = github['runners'][runner_name]
          if found
            {
              'registered' => true,
              'status' => found['status'],
              'busy' => found['busy'],
              'labels' => found['labels']
            }
          else
            { 'registered' => false, 'status' => nil, 'busy' => nil, 'labels' => [] }
          end
        end
      pair = {
        'index' => index,
        'project' => pair_info['project'],
        'runner_name' => runner_name,
        'containers' => {
          'runner' => runner,
          'dind' => dind
        },
        'lifecycle' => lifecycle,
        'github' => registration,
        'current_job' => nil,
        'resources' => {
          'runner' => runner ? stats[runner['name']] : nil,
          'dind' => dind ? stats[dind['name']] : nil
        },
        'recovery' => {
          'reset' => "bin/ci-runner #{app['app']} reset #{index}",
          'logs' => "bin/ci-runner #{app['app']} logs #{index}"
        }
      }
      add_pair_alerts(app, pair, runner, dind, lifecycle, registration, alerts)
      pair
    end

    def read_lifecycle(runner)
      unless runner
        return {
          'state' => 'absent', 'last_event' => nil, 'last_event_at' => nil,
          'current_job' => nil, 'worker_running' => false, 'error' => nil
        }
      end
      unless runner['running']
        return {
          'state' => 'stopped', 'last_event' => nil, 'last_event_at' => nil,
          'current_job' => nil, 'worker_running' => false, 'error' => nil
        }
      end
      res = @runner.call([@docker_bin, 'exec', runner['name'], 'sh', '-c', RUNNER_EXEC_SCRIPT], 8)
      unless res.ok?
        return {
          'state' => 'unknown', 'last_event' => nil, 'last_event_at' => nil,
          'current_job' => nil, 'worker_running' => false,
          'error' => safe_error(res.error || res.stderr)
        }
      end
      lines = res.stdout.lines.map(&:rstrip)
      worker = false
      if lines.first && lines.first.strip =~ /\AWORKER=([01])\z/
        worker = Regexp.last_match(1) == '1'
        lines = lines[1..-1] || []
      end
      LogLifecycle.parse(lines.join("\n"), worker)
    rescue StandardError => e
      {
        'state' => 'unknown', 'last_event' => nil, 'last_event_at' => nil,
        'current_job' => nil, 'worker_running' => false, 'error' => safe_error(e.message)
      }
    end

    def add_pair_alerts(app, pair, runner, dind, lifecycle, registration, alerts)
      app_name = app['app']
      index = pair['index']
      if runner.nil?
        alerts << alert('critical', app_name, index, 'runner_missing',
                        "#{pair['project']}: runner container is missing")
      elsif runner['state'] != 'running'
        alerts << alert('critical', app_name, index, 'runner_not_running',
                        "#{pair['project']}: runner container is #{runner['state']}")
      end
      if dind.nil?
        alerts << alert('critical', app_name, index, 'dind_missing',
                        "#{pair['project']}: dind container is missing")
      elsif dind['health'] && dind['health'] != 'healthy'
        alerts << alert('critical', app_name, index, 'dind_unhealthy',
                        "#{pair['project']}: dind health is #{dind['health']}")
      elsif dind['state'] != 'running'
        alerts << alert('critical', app_name, index, 'dind_not_running',
                        "#{pair['project']}: dind container is #{dind['state']}")
      end

      if runner && runner['running']
        state = lifecycle['state']
        if state == 'disconnected'
          alerts << alert('critical', app_name, index, 'runner_disconnected',
                          "#{pair['runner_name']}: local runner listener is disconnected/retrying (#{lifecycle['last_event']})")
        elsif state == 'unknown'
          alerts << alert('critical', app_name, index, 'lifecycle_unknown',
                          "#{pair['runner_name']}: could not read runner lifecycle (#{lifecycle['error']})")
        end
        if registration
          if registration['registered'] == false
            alerts << alert('warning', app_name, index, 'not_registered',
                            "#{pair['runner_name']}: runner container is up but has no GitHub registration")
          elsif registration['status'] == 'offline'
            alerts << alert('critical', app_name, index, 'runner_offline',
                            "#{pair['runner_name']}: container is running but GitHub reports the runner offline")
          end
          if registration['registered'] && registration['status'] == 'online' &&
             %w[idle busy].include?(state)
            github_busy = registration['busy'] == true
            local_busy = state == 'busy'
            if github_busy != local_busy
              alerts << alert('warning', app_name, index, 'busy_mismatch',
                              "#{pair['runner_name']}: GitHub busy=#{github_busy} but local state=#{state}")
            end
          end
        end
      end
    end

    def add_queue_alerts(apps, alerts)
      queued = apps.inject(0) { |sum, app| sum + app['queued_jobs'].length }
      return if queued <= 0
      idle_online = 0
      apps.each do |app|
        app['pairs'].each do |pair|
          reg = pair['github']
          idle_online += 1 if reg && reg['registered'] && reg['status'] == 'online' && reg['busy'] == false
        end
      end
      return if queued <= idle_online
      alerts << alert('warning', nil, nil, 'queue_backlog',
                      "#{queued} self-hosted job(s) queued but only #{idle_online} online idle runner(s)")
    end

    def apply_health(apps, alerts)
      apps.each do |app|
        app_alerts = alerts.select { |a| a['app'] == app['app'] }
        app['pairs'].each do |pair|
          pair_alerts = app_alerts.select { |a| a['pair'] == pair['index'] }
          pair['health'] = health_from(pair_alerts)
        end
        app['health'] = health_from(app_alerts)
      end
    end

    def health_from(alerts)
      return 'critical' if alerts.any? { |a| a['severity'] == 'critical' }
      return 'warning' if alerts.any? { |a| a['severity'] == 'warning' }
      'ok'
    end

    def build_summary(apps, alerts)
      pairs = apps.flat_map { |app| app['pairs'] }
      online = pairs.count { |p| p['github'] && p['github']['registered'] && p['github']['status'] == 'online' }
      offline = pairs.count { |p| p['github'] && p['github']['registered'] && p['github']['status'] == 'offline' }
      busy = pairs.count do |p|
        reg = p['github']
        if reg && reg['registered'] && reg['status'] == 'online'
          reg['busy'] == true
        else
          p['lifecycle']['state'] == 'busy'
        end
      end
      idle = online - pairs.count do |p|
        reg = p['github']
        reg && reg['registered'] && reg['status'] == 'online' && reg['busy'] == true
      end
      queued = apps.inject(0) { |sum, app| sum + app['queued_jobs'].length }
      active = apps.inject(0) { |sum, app| sum + app['active_jobs'].length }
      {
        'apps_total' => apps.length,
        'apps_configured' => apps.count { |a| a['configured'] },
        'pairs_total' => pairs.length,
        'pairs_running' => pairs.count { |p| p['containers']['runner'] && p['containers']['runner']['state'] == 'running' },
        'runners_online' => online,
        'runners_offline' => offline,
        'runners_busy' => busy,
        'runners_idle' => idle < 0 ? 0 : idle,
        'queued_jobs' => queued,
        'active_jobs' => active,
        'alerts_critical' => alerts.count { |a| a['severity'] == 'critical' },
        'alerts_warning' => alerts.count { |a| a['severity'] == 'warning' }
      }
    end

    def alert(severity, app, pair, code, message)
      {
        'severity' => severity,
        'app' => app,
        'pair' => pair,
        'code' => code,
        'message' => redact(message)
      }
    end

    def sort_alerts(alerts)
      rank = { 'critical' => 0, 'warning' => 1, 'info' => 2 }
      alerts.sort_by do |a|
        [rank[a['severity']] || 9, a['app'].to_s, a['pair'].to_i, a['code'].to_s]
      end
    end
  end
end
