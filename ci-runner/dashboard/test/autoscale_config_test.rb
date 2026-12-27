#!/usr/bin/env ruby
# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require_relative '../autoscale_config'

class AutoscaleConfigTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir('autoscale-config-test')
    @path = File.join(@dir, 'kyra.env')
    File.write(@path, <<~ENV)
      # Self-hosted runner config for kyra
      REPO_OWNER=d3vkit
      REPO_NAME=kyra_api
      # Old bounds comment stays
      CI_RUNNER_MIN=1
      CI_RUNNER_MAX=2
      STACK=rails
    ENV
    @store = RunnerDashboard::AutoscaleConfigStore.new(apps_dir: @dir)
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
  end

  def test_write_enabled_replaces_bounds_and_preserves_other_lines
    result = @store.write('kyra', 'enabled' => true, 'min' => 2, 'max' => 4)
    assert_equal true, result[:ok]
    assert_equal({ 'enabled' => true, 'min' => 2, 'max' => 4, 'error' => nil }, result[:autoscale])
    content = File.read(@path)
    assert_includes content, "# Self-hosted runner config for kyra\n"
    assert_includes content, "REPO_OWNER=d3vkit\n"
    assert_includes content, "STACK=rails\n"
    assert_includes content, "CI_RUNNER_MIN=2\n"
    assert_includes content, "CI_RUNNER_MAX=4\n"
    refute_includes content, 'CI_RUNNER_MIN=1'
    refute_includes content, 'CI_RUNNER_MAX=2'
  end

  def test_write_enabled_appends_missing_bounds
    File.write(@path, "REPO_OWNER=d3vkit\nREPO_NAME=kyra_api\n")
    result = @store.write('kyra', 'enabled' => true, 'min' => 1, 'max' => 3)
    assert_equal true, result[:ok]
    content = File.read(@path)
    assert_includes content, "CI_RUNNER_MIN=1\n"
    assert_includes content, "CI_RUNNER_MAX=3\n"
  end

  def test_write_disabled_removes_bounds
    result = @store.write('kyra', 'enabled' => false, 'min' => 9, 'max' => 9)
    assert_equal true, result[:ok]
    assert_equal({ 'enabled' => false, 'min' => nil, 'max' => nil, 'error' => nil }, result[:autoscale])
    content = File.read(@path)
    refute_includes content, 'CI_RUNNER_MIN'
    refute_includes content, 'CI_RUNNER_MAX'
    assert_includes content, 'REPO_OWNER=d3vkit'
    assert_includes content, '# Old bounds comment stays'
  end

  def test_write_rejects_invalid_values_without_touching_file
    original = File.read(@path)
    cases = [
      [{ 'enabled' => true, 'min' => 1 }, 'CI_RUNNER_MAX is required'],
      [{ 'enabled' => true, 'max' => 2 }, 'CI_RUNNER_MIN is required'],
      [{ 'enabled' => true, 'min' => 'x', 'max' => 2 }, 'CI_RUNNER_MIN must be an integer'],
      [{ 'enabled' => true, 'min' => 1, 'max' => 21 }, 'CI_RUNNER_MAX must be <= 20'],
      [{ 'enabled' => true, 'min' => 0, 'max' => 2 }, 'CI_RUNNER_MIN must be >= 1'],
      [{ 'enabled' => true, 'min' => 3, 'max' => 2 }, 'CI_RUNNER_MIN must be <= CI_RUNNER_MAX'],
      [{ 'enabled' => 'yes', 'min' => 1, 'max' => 2 }, 'enabled must be true or false'],
      [{ 'enabled' => true, 'min' => 1, 'max' => 2, 'bogus' => 1 }, 'unknown option']
    ]
    cases.each do |payload, expected|
      result = @store.write('kyra', payload)
      assert_equal false, result[:ok], payload.inspect
      assert_equal 400, result[:status], payload.inspect
      assert_includes result[:error], expected, payload.inspect
      assert_equal original, File.read(@path), payload.inspect
    end
  end

  def test_write_rejects_unknown_or_invalid_app
    result = @store.write('nope', 'enabled' => false)
    assert_equal false, result[:ok]
    assert_equal 404, result[:status]
    assert_includes result[:error], 'unknown app'

    result = @store.write('../kyra', 'enabled' => false)
    assert_equal false, result[:ok]
    assert_equal 400, result[:status]
    assert_includes result[:error], 'invalid app'
  end

  def test_write_handles_utf8_comments_under_us_ascii_default_external
    File.write(@path, "# bounds — keep this\nREPO_OWNER=d3vkit\nCI_RUNNER_MIN=1\nCI_RUNNER_MAX=2\n")
    old = Encoding.default_external
    begin
      Encoding.default_external = Encoding::US_ASCII
      result = @store.write('kyra', 'enabled' => true, 'min' => 2, 'max' => 3)
    ensure
      Encoding.default_external = old
    end
    assert_equal true, result[:ok]
    content = File.read(@path, encoding: 'UTF-8')
    assert_includes content, '# bounds — keep this'
    assert_includes content, 'CI_RUNNER_MIN=2'
    assert_includes content, 'CI_RUNNER_MAX=3'
  end

  def test_write_preserves_file_mode
    File.chmod(0o640, @path)
    assert_equal true, @store.write('kyra', 'enabled' => true, 'min' => 1, 'max' => 2)[:ok]
    assert_equal 0o640, File.stat(@path).mode & 0o777
  end
end
