#!/usr/bin/env ruby

require "tmpdir"
require "stringio"
require_relative "../lib/hyprinator"

class FakeExecutor
  attr_reader :calls

  def initialize(clients: [], fail_on: nil)
    @clients = clients
    @calls = []
    @fail_on = fail_on
  end

  def run(*cmd)
    @calls << cmd
    return [true, JSON.dump(@clients)] if cmd == ["hyprctl", "-j", "clients"]
    return [false, "forced failure"] if @fail_on && cmd.join(" ").include?(@fail_on)

    [true, "ok"]
  end
end

module TinyTest
  module_function

  def assert(message = "assertion failed")
    raise message unless yield
  end

  def assert_equal(expected, actual, message = nil)
    return if expected == actual

    raise(message || "Expected #{expected.inspect}, got #{actual.inspect}")
  end

  def assert_includes(haystack, needle, message = nil)
    return if haystack.include?(needle)

    raise(message || "Expected to include #{needle.inspect} in #{haystack.inspect}")
  end

  def assert_raises(error_class)
    begin
      yield
    rescue error_class
      return true
    end

    raise "Expected #{error_class}, but nothing was raised"
  end
end

def write_config(dir, body)
  path = File.join(dir, ".tmuxinator.yml")
  File.write(path, body)
  path
end

def test_parse_and_plan
  Dir.mktmpdir do |dir|
    path = write_config(dir, <<~YAML)
      name: sample
      root: ~/code/example
      windows:
        - "2":
            panes:
              - app: chromium --new-window
        - "1":
            root: ~/code/example/api
            panes:
              - npm run dev
              - app: ghostty
    YAML

    cfg = Hyprinator::ProjectConfig.load(path)
    TinyTest.assert_equal([1, 2], cfg.workspace_ids)
    TinyTest.assert_equal(3, cfg.launches.length)

    clients = [
      { "address" => "0xabc", "workspace" => { "id" => 1 } },
      { "address" => "0xdef", "workspace" => { "id" => 5 } },
      { "address" => "0xghi", "workspace" => { "id" => 2 } }
    ]
    plan = Hyprinator::Planner.new(cfg, clients).build
    TinyTest.assert_equal(["0xabc", "0xghi"], plan.close_addresses)
  end
end

def test_reject_non_numeric_workspace
  Dir.mktmpdir do |dir|
    path = write_config(dir, <<~YAML)
      windows:
        - editor: npm run dev
    YAML

    TinyTest.assert_raises(Hyprinator::ConfigError) do
      Hyprinator::ProjectConfig.load(path)
    end
  end
end

def test_plain_string_defaults_to_ghostty
  Dir.mktmpdir do |dir|
    path = write_config(dir, <<~YAML)
      root: ~/code/app
      windows:
        - "1":
            panes:
              - npm run dev
    YAML

    cfg = Hyprinator::ProjectConfig.load(path)
    runner = Hyprinator::Runner.new(executor: FakeExecutor.new, dry_run: true)
    rendered = runner.render_launch_command(cfg.launches.first)

    TinyTest.assert_includes(rendered, "xdg-terminal-exec --dir=")
    TinyTest.assert_includes(rendered, "npm run dev; exec bash")
  end
end

def test_runner_executes_close_then_launch
  Dir.mktmpdir do |dir|
    path = write_config(dir, <<~YAML)
      windows:
        - "1":
            panes:
              - app: chromium
              - echo hello
    YAML

    cfg = Hyprinator::ProjectConfig.load(path)
    executor = FakeExecutor.new(
      clients: [{ "address" => "0xaaa", "workspace" => { "id" => 1 } }]
    )
    out = StringIO.new
    runner = Hyprinator::Runner.new(executor: executor, io: out, err: out, delay_ms: 0)
    code = runner.run(cfg)

    TinyTest.assert_equal(0, code)
    joined = executor.calls.map { |c| c.join(" ") }
    close_idx = joined.index { |s| s.include?("dispatch closewindow") }
    exec_idx = joined.index { |s| s.include?("dispatch exec") }
    TinyTest.assert("close should happen before launch") { !close_idx.nil? && !exec_idx.nil? && close_idx < exec_idx }
  end
end

def test_dry_run_does_not_execute_actions
  Dir.mktmpdir do |dir|
    path = write_config(dir, <<~YAML)
      windows:
        - "1":
            app: chromium
    YAML

    cfg = Hyprinator::ProjectConfig.load(path)
    executor = FakeExecutor.new(clients: [{ "address" => "0xaaa", "workspace" => { "id" => 1 } }])
    out = StringIO.new
    runner = Hyprinator::Runner.new(executor: executor, io: out, err: out, dry_run: true, delay_ms: 0)
    runner.run(cfg)

    calls = executor.calls.map { |c| c.join(" ") }
    TinyTest.assert_equal(1, calls.length)
    TinyTest.assert_includes(calls.first, "hyprctl -j clients")
  end
end

tests = [
  :test_parse_and_plan,
  :test_reject_non_numeric_workspace,
  :test_plain_string_defaults_to_ghostty,
  :test_runner_executes_close_then_launch,
  :test_dry_run_does_not_execute_actions
]

passes = 0
tests.each do |test_name|
  send(test_name)
  puts "PASS #{test_name}"
  passes += 1
rescue StandardError => e
  warn "FAIL #{test_name}: #{e.class}: #{e.message}"
  warn e.backtrace.first
  exit(1)
end

puts "\n#{passes}/#{tests.length} tests passed"
