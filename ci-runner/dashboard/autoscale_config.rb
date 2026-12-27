#!/usr/bin/env ruby
# frozen_string_literal: true

# Validates and writes per-app autoscale bounds (CI_RUNNER_MIN / CI_RUNNER_MAX) in
# ci-runner/apps/<app>.env for the dashboard GUI (VEN-1619). Only the two keys are
# touched; comments and other settings are preserved, and the write is atomic.
#
# Ruby 2.6 syntax floor (see collector.rb).

module RunnerDashboard
  class AutoscaleConfigStore
    MAX_REPLICAS = 20
    KEY_MIN = 'CI_RUNNER_MIN'
    KEY_MAX = 'CI_RUNNER_MAX'
    ALLOWED_KEYS = %w[enabled min max].freeze

    def initialize(options = {})
      @apps_dir = options.fetch(:apps_dir, File.expand_path('../apps', __dir__))
      @mutex = Mutex.new
    end

    def write(app, payload)
      app = app.to_s
      return error(400, 'invalid app name') unless app =~ /\A[a-z0-9][a-z0-9_-]*\z/
      data = payload.is_a?(Hash) ? payload : nil
      return error(400, 'request body must be a JSON object') unless data
      data = data.each_with_object({}) { |(key, value), out| out[key.to_s] = value }
      unknown = data.keys - ALLOWED_KEYS
      return error(400, "unknown option(s): #{unknown.join(', ')}") unless unknown.empty?

      path = File.join(@apps_dir, "#{app}.env")
      return error(404, "unknown app #{app.inspect} (no ci-runner/apps/#{app}.env)") unless File.file?(path)

      enabled = data.key?('enabled') ? data['enabled'] : true
      return error(400, 'enabled must be true or false') unless enabled == true || enabled == false

      min = nil
      max = nil
      if enabled
        min = parse_int(data['min'])
        max = parse_int(data['max'])
        return error(400, "#{KEY_MIN} is required") if min.nil? && blank?(data['min'])
        return error(400, "#{KEY_MAX} is required") if max.nil? && blank?(data['max'])
        return error(400, "#{KEY_MIN} must be an integer") if min.nil?
        return error(400, "#{KEY_MAX} must be an integer") if max.nil?
        return error(400, "#{KEY_MIN} must be >= 1") if min < 1
        return error(400, "#{KEY_MAX} must be >= 1") if max < 1
        return error(400, "#{KEY_MAX} must be <= #{MAX_REPLICAS}") if max > MAX_REPLICAS
        return error(400, "#{KEY_MIN} must be <= #{KEY_MAX}") if min > max
      end

      @mutex.synchronize { update_file(path, enabled, min, max) }
      config =
        if enabled
          { 'enabled' => true, 'min' => min, 'max' => max, 'error' => nil }
        else
          { 'enabled' => false, 'min' => nil, 'max' => nil, 'error' => nil }
        end
      { ok: true, autoscale: config }
    rescue SystemCallError => e
      error(500, "could not update ci-runner/apps/#{app}.env: #{e.message}")
    end

    private

    def error(status, message)
      { ok: false, status: status, error: message }
    end

    def blank?(value)
      value.nil? || value.to_s.strip.empty?
    end

    def parse_int(value)
      return nil if blank?(value)
      str = value.to_s.strip
      return nil unless str =~ /\A[0-9]+\z/
      str.to_i
    end

    def update_file(path, enabled, min, max)
      # The LaunchAgent runs without a UTF-8 locale on macOS (default external US-ASCII), and
      # app env files contain UTF-8 comments — read/write bytes as UTF-8 explicitly.
      original = File.read(path, encoding: 'UTF-8')
      out = []
      wrote_min = false
      wrote_max = false
      original.each_line do |line|
        stripped = line.strip
        if stripped =~ /\A(?:export\s+)?#{KEY_MIN}\s*=/
          if enabled
            out << "#{KEY_MIN}=#{min}\n" unless wrote_min
            wrote_min = true
          end
        elsif stripped =~ /\A(?:export\s+)?#{KEY_MAX}\s*=/
          if enabled
            out << "#{KEY_MAX}=#{max}\n" unless wrote_max
            wrote_max = true
          end
        else
          out << line
        end
      end
      if enabled
        out << "\n" if !out.empty? && !out.last.end_with?("\n")
        out << "#{KEY_MIN}=#{min}\n" unless wrote_min
        out << "#{KEY_MAX}=#{max}\n" unless wrote_max
      end
      content = out.join
      content += "\n" if !content.empty? && !content.end_with?("\n")
      return if content == original

      tmp = nil
      begin
        tmp = File.join(File.dirname(path), ".#{File.basename(path)}.tmp.#{Process.pid}.#{rand(1_000_000)}")
        File.binwrite(tmp, content)
        File.chmod(File.stat(path).mode & 0o7777, tmp)
        File.rename(tmp, path)
        tmp = nil
      ensure
        File.delete(tmp) if tmp && File.exist?(tmp)
      end
    end
  end
end
