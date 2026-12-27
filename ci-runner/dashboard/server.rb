#!/usr/bin/env ruby
# frozen_string_literal: true

# Local web dashboard for the shared self-hosted CI runners. Serves the UI from
# public/, a read-only JSON snapshot at /api/status, live job logs, and local
# maintenance actions (the Linear ticket archiver and runner recovery actions).
# Polls Docker, runner logs and GitHub in a background thread; binds 127.0.0.1
# by default. With an autoscaler attached, each poll also reconciles apps that
# configure CI_RUNNER_MIN / CI_RUNNER_MAX (see autoscaler.rb).
#
# Ruby 2.6 syntax floor (see collector.rb).

require 'json'
require 'optparse'
require 'socket'
require 'time'
require_relative 'collector'
require_relative 'actions'
require_relative 'autoscaler'
require_relative 'autoscale_config'

module RunnerDashboard
  class DashboardServer
    STATIC_FILES = {
      '/' => ['index.html', 'text/html; charset=utf-8'],
      '/index.html' => ['index.html', 'text/html; charset=utf-8'],
      '/app.js' => ['app.js', 'application/javascript; charset=utf-8'],
      '/style.css' => ['style.css', 'text/css; charset=utf-8']
    }.freeze
    CSP = "default-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self'; " \
          "img-src 'self' data:; base-uri 'none'; frame-ancestors 'none'"
    HEADER_LIMIT = 32 * 1024
    BODY_LIMIT = 64 * 1024

    attr_reader :host, :port, :interval

    def initialize(options = {})
      @collector = options.fetch(:collector)
      @actions = options.fetch(:actions) { ActionRunner.new }
      @autoscaler = options[:autoscaler]
      @config_store = options[:config_store] || AutoscaleConfigStore.new
      @public_dir = options.fetch(:public_dir, File.expand_path('public', __dir__))
      @host = options.fetch(:host, '127.0.0.1')
      @port = options.fetch(:port, 8787)
      @interval = options.fetch(:interval, 15)
      @logger = options.fetch(:logger, $stderr)
      @mutex = Mutex.new
      @snapshot = nil
      @last_error = nil
      @stop = false
    end

    def listen
      @server = TCPServer.new(@host, @port)
      @port = @server.addr[1]
      self
    end

    def start
      listen unless @server
      refresh!
      @poller = Thread.new { poll_loop }
      serve_loop
    ensure
      stop
    end

    def start_background
      listen
      refresh!
      @poller = Thread.new { poll_loop }
      @server_thread = Thread.new { serve_loop }
      self
    end

    def request_stop
      @stop = true
    end

    def stop
      @stop = true
      begin
        @server.close if @server && !@server.closed?
      rescue StandardError
        nil
      end
      if @poller && @poller.alive?
        @poller.kill
      end
      if @server_thread
        @server_thread.join(2)
        @server_thread.kill if @server_thread.alive?
      end
    end

    def snapshot
      @mutex.synchronize { @snapshot }
    end

    def refresh!
      collected = @collector.collect
      @mutex.synchronize do
        @snapshot = collected
        @last_error = nil
      end
      if @autoscaler
        begin
          @autoscaler.tick(collected)
        rescue StandardError => e
          log("autoscaler error: #{e.class}: #{e.message}")
        end
      end
    rescue StandardError => e
      message = "#{e.class}: #{e.message}"
      @mutex.synchronize do
        if @snapshot
          @snapshot = @snapshot.merge(
            'stale' => true,
            'last_error' => message,
            'errors' => (@snapshot['errors'] || []) + [{ 'source' => 'collector', 'message' => message }]
          )
        else
          @snapshot = {
            'generated_at' => Time.now.utc.iso8601,
            'stale' => true,
            'last_error' => message,
            'summary' => {},
            'alerts' => [],
            'errors' => [{ 'source' => 'collector', 'message' => message }],
            'apps' => [],
            'unknown_pairs' => []
          }
        end
        @last_error = message
      end
    end

    private

    def poll_loop
      until @stop
        sleep(@interval)
        break if @stop
        refresh!
      end
    end

    def serve_loop
      until @stop
        ready = begin
          IO.select([@server], nil, nil, 0.5)
        rescue IOError, Errno::EBADF
          break if @stop
          raise
        end
        next unless ready
        begin
          client = @server.accept
        rescue IOError, Errno::EBADF
          break if @stop
          raise
        end
        handle_client(client)
      end
    rescue StandardError => e
      log("server loop error: #{e.class}: #{e.message}") unless @stop
    end

    def handle_client(client)
      request = read_request(client)
      return unless request
      method = request[:method]
      unless %w[GET HEAD POST].include?(method)
        send_response(client, 405, 'Method Not Allowed',
                      { 'Allow' => 'GET, HEAD', 'Content-Type' => 'text/plain; charset=utf-8' },
                      "Method not allowed\n", method == 'HEAD')
        return
      end
      route(client, request, method == 'HEAD')
    rescue StandardError => e
      log("request error: #{e.class}: #{e.message}")
      begin
        send_response(client, 500, 'Internal Server Error',
                      { 'Content-Type' => 'text/plain; charset=utf-8' }, "Internal server error\n", false)
      rescue StandardError
        nil
      end
    ensure
      client.close if client && !client.closed?
    end

    def read_request(client)
      buffer = +''
      deadline = Time.now + 5
      header_end = nil
      separator = nil
      loop do
        if (index = buffer.index("\r\n\r\n"))
          header_end = index
          separator = "\r\n\r\n"
          break
        elsif (index = buffer.index("\n\n"))
          header_end = index
          separator = "\n\n"
          break
        end
        if buffer.bytesize > HEADER_LIMIT
          send_response(client, 431, 'Request Header Fields Too Large',
                        { 'Content-Type' => 'text/plain; charset=utf-8' }, "Headers too large\n", false)
          return nil
        end
        remaining = deadline - Time.now
        if remaining <= 0 || IO.select([client], nil, nil, remaining).nil?
          send_response(client, 408, 'Request Timeout',
                        { 'Content-Type' => 'text/plain; charset=utf-8' }, "Request timeout\n", false)
          return nil
        end
        begin
          buffer << client.read_nonblock(8192)
        rescue IO::WaitReadable
          next
        rescue EOFError
          break
        end
      end
      return nil if header_end.nil?
      header_text = buffer.byteslice(0, header_end).to_s
      rest = buffer.byteslice(header_end + separator.bytesize, buffer.bytesize).to_s
      lines = header_text.split(/\r?\n/)
      first_line = lines.shift.to_s.strip
      return nil if first_line.empty?
      method, target, _version = first_line.split(' ')
      return nil if method.nil? || target.nil?
      headers = {}
      lines.each do |line|
        key, value = line.split(':', 2)
        next if key.nil? || value.nil?
        headers[key.strip.downcase] = value.strip
      end
      content_length = headers['content-length'] ? headers['content-length'].to_i : 0
      if content_length > BODY_LIMIT
        send_response(client, 413, 'Payload Too Large',
                      { 'Content-Type' => 'text/plain; charset=utf-8' }, "Body too large\n", false)
        return nil
      end
      body = rest
      while body.bytesize < content_length
        remaining = deadline - Time.now
        if remaining <= 0 || IO.select([client], nil, nil, remaining).nil?
          send_response(client, 408, 'Request Timeout',
                        { 'Content-Type' => 'text/plain; charset=utf-8' }, "Request timeout\n", false)
          return nil
        end
        begin
          body << client.read_nonblock(8192)
        rescue IO::WaitReadable
          next
        rescue EOFError
          break
        end
      end
      body = body.byteslice(0, content_length).to_s
      path = target.split('?', 2).first
      path = '/' if path.nil? || path.empty?
      { method: method.upcase, path: path, headers: headers, body: body }
    rescue StandardError
      nil
    end

    def route(client, request, head)
      path = request[:path]
      method = request[:method]
      if (match = path.match(%r{\A/api/actions/([A-Za-z0-9_-]+)(?:/|\z)}))
        handle_action(client, request, head, match[1])
        return
      end
      if path.start_with?('/api/autoscale/')
        handle_autoscale_config(client, request, head, path.sub('/api/autoscale/', ''))
        return
      end
      unless %w[GET HEAD].include?(method)
        send_response(client, 405, 'Method Not Allowed',
                      { 'Allow' => 'GET, HEAD', 'Content-Type' => 'text/plain; charset=utf-8' },
                      "Method not allowed\n", head)
        return
      end
      if (match = path.match(%r{\A/api/jobs/([A-Za-z0-9_-]+)/(\d+)/log\z}))
        handle_job_log(client, match[1], match[2], head)
        return
      end
      case path
      when '/healthz'
        send_json(client, { 'ok' => true }, head)
      when '/api/status'
        data = snapshot
        if data
          send_json(client, data, head)
        else
          send_json(client, { 'loading' => true }, head)
        end
      else
        static = STATIC_FILES[path]
        if static
          serve_static(client, static[0], static[1], head)
        else
          send_text(client, 404, 'Not Found', "Not found\n", head)
        end
      end
    end

    def loopback_host?
      %w[127.0.0.1 localhost ::1].include?(@host)
    end

    def allowed_origin?(origin)
      allowed = [
        "http://127.0.0.1:#{@port}",
        "http://localhost:#{@port}",
        "http://[::1]:#{@port}"
      ]
      allowed.include?(origin)
    end

    def reason_for(status)
      {
        400 => 'Bad Request',
        403 => 'Forbidden',
        404 => 'Not Found',
        409 => 'Conflict',
        413 => 'Payload Too Large',
        415 => 'Unsupported Media Type',
        500 => 'Internal Server Error'
      }[status] || 'Error'
    end

    def authorize_action!(client, request, head)
      unless loopback_host?
        send_json(client, { 'error' => 'actions are disabled unless the dashboard binds to localhost' },
                  head, 403, 'Forbidden')
        return false
      end
      headers = request[:headers] || {}
      if headers['x-runner-dashboard-action'].to_s != '1'
        send_json(client, { 'error' => 'missing X-Runner-Dashboard-Action header' }, head, 403, 'Forbidden')
        return false
      end
      unless headers['content-type'].to_s.downcase.start_with?('application/json')
        send_json(client, { 'error' => 'Content-Type must be application/json' },
                  head, 415, 'Unsupported Media Type')
        return false
      end
      origin = headers['origin']
      if origin && !allowed_origin?(origin)
        send_json(client, { 'error' => 'cross-origin action request rejected' }, head, 403, 'Forbidden')
        return false
      end
      true
    end

    def parse_action_body(client, request, head)
      body = request[:body].to_s
      if body.strip.empty?
        send_json(client, { 'error' => 'request body must be a JSON object' }, head, 400, 'Bad Request')
        return nil
      end
      parsed = JSON.parse(body)
      unless parsed.is_a?(Hash)
        send_json(client, { 'error' => 'request body must be a JSON object' }, head, 400, 'Bad Request')
        return nil
      end
      parsed
    rescue JSON::ParserError => e
      send_json(client, { 'error' => "invalid JSON: #{e.message}" }, head, 400, 'Bad Request')
      nil
    end

    def handle_action(client, request, head, action)
      unless RunnerDashboard::ActionRunner::ACTIONS.include?(action)
        send_text(client, 404, 'Not Found', "Not found\n", head)
        return
      end
      path = request[:path]
      method = request[:method]
      if path == "/api/actions/#{action}"
        handle_action_summary(client, method, head, action)
      elsif path == "/api/actions/#{action}/runs"
        handle_action_start(client, request, head, action)
      elsif (match = path.match(%r{\A/api/actions/#{Regexp.escape(action)}/runs/(\d+)\z}))
        handle_action_detail(client, method, head, action, match[1])
      elsif (match = path.match(%r{\A/api/actions/#{Regexp.escape(action)}/runs/(\d+)/cancel\z}))
        handle_action_cancel(client, request, head, action, match[1])
      else
        send_text(client, 404, 'Not Found', "Not found\n", head)
      end
    rescue StandardError => e
      log("action error: #{e.class}: #{e.message}")
      send_json(client, { 'error' => 'action failed' }, head, 500, 'Internal Server Error')
    end

    def handle_autoscale_config(client, request, head, app)
      unless request[:method] == 'POST'
        send_response(client, 405, 'Method Not Allowed',
                      { 'Allow' => 'POST', 'Content-Type' => 'application/json; charset=utf-8' },
                      '{"error":"method not allowed"}', head)
        return
      end
      return unless authorize_action!(client, request, head)
      payload = parse_action_body(client, request, head)
      return if payload.nil?
      result = @config_store.write(app, payload)
      if result[:ok]
        send_json(client, { 'app' => app, 'autoscale' => result[:autoscale] }, head)
      else
        status = result[:status] || 400
        send_json(client, { 'error' => result[:error] }, head, status, reason_for(status))
      end
    rescue StandardError => e
      log("autoscale config error: #{e.class}: #{e.message}")
      send_json(client, { 'error' => 'autoscale config update failed' }, head, 500, 'Internal Server Error')
    end

    def handle_action_summary(client, method, head, action)
      unless %w[GET HEAD].include?(method)
        send_response(client, 405, 'Method Not Allowed',
                      { 'Allow' => 'GET, HEAD', 'Content-Type' => 'application/json; charset=utf-8' },
                      '{"error":"method not allowed"}', head)
        return
      end
      summary = @actions.summary(action)
      summary = summary.merge('actions_enabled' => loopback_host?, 'bind_host' => @host)
      send_json(client, summary, head)
    end

    def handle_action_start(client, request, head, action)
      unless request[:method] == 'POST'
        send_response(client, 405, 'Method Not Allowed',
                      { 'Allow' => 'POST', 'Content-Type' => 'application/json; charset=utf-8' },
                      '{"error":"method not allowed"}', head)
        return
      end
      return unless authorize_action!(client, request, head)
      payload = parse_action_body(client, request, head)
      return if payload.nil?
      if action == 'runner'
        guard = runner_busy_guard(payload)
        if guard
          send_json(client, guard, head, 409, reason_for(409))
          return
        end
      end
      result = @actions.start(payload, action)
      if result.is_a?(Hash) && result[:ok] == false
        status = result[:status] || 400
        send_json(client, { 'error' => result[:error] }, head, status, reason_for(status))
      else
        send_json(client, result, head)
      end
    end

    def handle_action_detail(client, method, head, action, id)
      unless %w[GET HEAD].include?(method)
        send_response(client, 405, 'Method Not Allowed',
                      { 'Allow' => 'GET, HEAD', 'Content-Type' => 'application/json; charset=utf-8' },
                      '{"error":"method not allowed"}', head)
        return
      end
      run = @actions.run_detail(id, action)
      if run
        send_json(client, run, head)
      else
        send_json(client, { 'error' => 'run not found' }, head, 404, 'Not Found')
      end
    end

    def handle_action_cancel(client, request, head, action, id)
      unless request[:method] == 'POST'
        send_response(client, 405, 'Method Not Allowed',
                      { 'Allow' => 'POST', 'Content-Type' => 'application/json; charset=utf-8' },
                      '{"error":"method not allowed"}', head)
        return
      end
      return unless authorize_action!(client, request, head)
      result = @actions.cancel(id, action)
      if result.is_a?(Hash) && result[:ok] == false
        status = result[:status] || 400
        payload = { 'error' => result[:error] }
        payload['run'] = result[:run] if result[:run]
        send_json(client, payload, head, status, reason_for(status))
      else
        send_json(client, result, head)
      end
    end

    # Reset/down kill any job in flight on the app's pairs. Refuse unless the
    # caller explicitly forces it, so a routine recovery click can't silently
    # terminate a running CI job.
    def runner_busy_guard(payload)
      command = payload['command'].to_s.strip.downcase
      return nil unless %w[reset down].include?(command)
      return nil if payload['force'] == true
      app = payload['app'].to_s.strip
      return nil if app.empty?
      busy = busy_pair_names(app)
      return nil if busy.empty?
      {
        'error' => "#{app} has a running job on #{busy.join(', ')} — reset/down would kill it. " \
                   'Wait for the job to finish or retry with force=true.'
      }
    end

    def busy_pair_names(app)
      data = snapshot
      return [] unless data
      app_data = (data['apps'] || []).find { |item| item['app'] == app }
      return [] unless app_data
      (app_data['pairs'] || []).select do |pair|
        lifecycle = pair['lifecycle'] || {}
        github = pair['github'] || {}
        pair['current_job'] || lifecycle['state'] == 'busy' || github['busy'] == true
      end.map do |pair|
        pair['runner_name'] || "pair #{pair['index']}"
      end
    end

    def handle_job_log(client, app, job_id, head)
      current_snapshot = snapshot
      result =
        if @collector.respond_to?(:job_log)
          @collector.job_log(app, job_id, current_snapshot)
        else
          { 'app' => app, 'job_id' => job_id, 'available' => false, 'error' => 'job logs unavailable' }
        end
      send_json(client, result, head)
    rescue StandardError => e
      log("job log error: #{e.class}: #{e.message}")
      send_json(client, { 'app' => app, 'job_id' => job_id, 'available' => false,
                          'error' => 'job log fetch failed' }, head)
    end

    def serve_static(client, filename, content_type, head)
      file_path = File.expand_path(File.join(@public_dir, filename))
      unless file_path.start_with?(File.expand_path(@public_dir) + File::SEPARATOR) && File.file?(file_path)
        send_text(client, 404, 'Not Found', "Not found\n", head)
        return
      end
      body = File.binread(file_path)
      headers = {
        'Content-Type' => content_type,
        'Content-Security-Policy' => CSP,
        'X-Content-Type-Options' => 'nosniff',
        'Referrer-Policy' => 'no-referrer'
      }
      send_response(client, 200, 'OK', headers, body, head)
    end

    def send_json(client, object, head, status = 200, reason = 'OK')
      body = JSON.generate(object)
      headers = {
        'Content-Type' => 'application/json; charset=utf-8',
        'X-Content-Type-Options' => 'nosniff',
        'Referrer-Policy' => 'no-referrer'
      }
      send_response(client, status, reason, headers, body, head)
    end

    def send_text(client, status, reason, body, head)
      send_response(client, status, reason,
                    { 'Content-Type' => 'text/plain; charset=utf-8',
                      'X-Content-Type-Options' => 'nosniff' },
                    body, head)
    end

    def send_response(client, status, reason, headers, body, head)
      body = body.to_s
      out = +"HTTP/1.1 #{status} #{reason}\r\n"
      headers = headers.merge(
        'Content-Length' => body.bytesize.to_s,
        'Cache-Control' => 'no-store',
        'Connection' => 'close'
      )
      headers.each { |key, value| out << "#{key}: #{value}\r\n" }
      out << "\r\n"
      out << body unless head
      client.write(out)
    rescue Errno::EPIPE, Errno::ECONNRESET, IOError
      nil
    end

    def log(message)
      @logger.puts("runner-dashboard: #{message}") if @logger
    rescue StandardError
      nil
    end
  end

  module CLI
    module_function

    def run(argv)
      options = parse_options(argv)
      return 0 if options[:help]
      collector = Collector.new
      if options[:once]
        STDOUT.puts(JSON.pretty_generate(collector.collect))
        return 0
      end
      actions = ActionRunner.new
      autoscaler = options[:no_autoscale] ? nil : Autoscaler.new(actions: actions, logger: $stderr)
      server = DashboardServer.new(
        collector: collector,
        actions: actions,
        autoscaler: autoscaler,
        host: options[:host],
        port: options[:port],
        interval: options[:interval]
      )
      if options[:host] != '127.0.0.1' && options[:host] != 'localhost' && options[:host] != '::1'
        $stderr.puts("runner-dashboard: warning — binding #{options[:host]}; the dashboard is intended for localhost only")
      end
      trap('INT') { server.request_stop }
      trap('TERM') { server.request_stop }
      begin
        server.listen
      rescue Errno::EADDRINUSE
        $stderr.puts("runner-dashboard: port #{options[:port]} is already in use on #{options[:host]}; try --port <other>")
        return 1
      rescue StandardError => e
        $stderr.puts("runner-dashboard: cannot listen on #{options[:host]}:#{options[:port]}: #{e.message}")
        return 1
      end
      $stderr.puts("runner-dashboard: serving http://#{options[:host]}:#{server.port}/ (local ops, Ctrl-C to stop)")
      server.start
      0
    rescue Interrupt
      0
    end

    def parse_options(argv)
      options = { host: '127.0.0.1', port: 8787, interval: 15, once: false, no_autoscale: false, help: false }
      parser = OptionParser.new do |opts|
        opts.banner = 'Usage: bin/runner-dashboard [options]'
        opts.on('--port PORT', Integer, 'Port to listen on (default 8787)') do |port|
          if port < 0 || port > 65_535
            raise OptionParser::InvalidArgument, "--port must be 0..65535, got #{port}"
          end
          options[:port] = port
        end
        opts.on('--host HOST', String, 'Address to bind (default 127.0.0.1)') { |host| options[:host] = host }
        opts.on('--interval SECONDS', Integer, 'Background poll interval (default 15)') do |interval|
          if interval < 1
            raise OptionParser::InvalidArgument, '--interval must be >= 1'
          end
          options[:interval] = interval
        end
        opts.on('--once', 'Collect one snapshot, print JSON, and exit') { options[:once] = true }
        opts.on('--no-autoscale', 'Disable automatic scaling of runner pairs') { options[:no_autoscale] = true }
        opts.on('-h', '--help', 'Show this help') do
          puts opts
          options[:help] = true
        end
      end
      remaining = parser.parse(argv)
      unless remaining.empty?
        $stderr.puts("runner-dashboard: unexpected argument(s): #{remaining.join(' ')}")
        $stderr.puts(parser)
        exit 2
      end
      options
    rescue OptionParser::ParseError => e
      $stderr.puts("runner-dashboard: #{e.message}")
      $stderr.puts(parser) if parser
      exit 2
    end
  end
end

if $PROGRAM_NAME == __FILE__
  exit(RunnerDashboard::CLI.run(ARGV))
end
