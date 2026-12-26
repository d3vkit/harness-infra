#!/usr/bin/env ruby
# frozen_string_literal: true

# Local, read-only web dashboard for the shared self-hosted CI runners.
# Serves the UI from public/ and a JSON snapshot at /api/status. Polls Docker,
# runner logs and GitHub in a background thread; binds 127.0.0.1 by default.
#
# Ruby 2.6 syntax floor (see collector.rb).

require 'json'
require 'optparse'
require 'socket'
require 'time'
require_relative 'collector'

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

    attr_reader :host, :port, :interval

    def initialize(options = {})
      @collector = options.fetch(:collector)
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
      path = request[:path]
      unless %w[GET HEAD].include?(method)
        send_response(client, 405, 'Method Not Allowed',
                      { 'Allow' => 'GET, HEAD', 'Content-Type' => 'text/plain; charset=utf-8' },
                      "Method not allowed\n", method == 'HEAD')
        return
      end
      route(client, path, method == 'HEAD')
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
      loop do
        break if buffer =~ /\r?\n\r?\n/
        remaining = deadline - Time.now
        if remaining <= 0
          send_response(client, 408, 'Request Timeout',
                        { 'Content-Type' => 'text/plain; charset=utf-8' }, "Request timeout\n", false)
          return nil
        end
        ready = IO.select([client], nil, nil, remaining)
        if ready.nil?
          send_response(client, 408, 'Request Timeout',
                        { 'Content-Type' => 'text/plain; charset=utf-8' }, "Request timeout\n", false)
          return nil
        end
        begin
          chunk = client.read_nonblock(4096)
          buffer << chunk
        rescue IO::WaitReadable
          next
        rescue EOFError
          break
        end
      end
      first_line = buffer.lines.first.to_s.strip
      return nil if first_line.empty?
      method, target, _version = first_line.split(' ')
      return nil if method.nil? || target.nil?
      path = target.split('?', 2).first
      path = '/' if path.nil? || path.empty?
      { method: method.upcase, path: path }
    rescue StandardError
      nil
    end

    def route(client, path, head)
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

    def send_json(client, object, head)
      body = JSON.generate(object)
      headers = {
        'Content-Type' => 'application/json; charset=utf-8',
        'X-Content-Type-Options' => 'nosniff',
        'Referrer-Policy' => 'no-referrer'
      }
      send_response(client, 200, 'OK', headers, body, head)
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
      server = DashboardServer.new(
        collector: collector,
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
      $stderr.puts("runner-dashboard: serving http://#{options[:host]}:#{server.port}/ (read-only, Ctrl-C to stop)")
      server.start
      0
    rescue Interrupt
      0
    end

    def parse_options(argv)
      options = { host: '127.0.0.1', port: 8787, interval: 15, once: false, help: false }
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
