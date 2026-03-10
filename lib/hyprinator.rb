require "json"
require "open3"
require "optparse"
require "pathname"
require "shellwords"
require "yaml"

module Hyprinator
  class Error < StandardError; end
  class ConfigError < Error; end
  class RuntimeError < Error; end

  Launch = Struct.new(:workspace, :mode, :command, :root, :order, keyword_init: true)
  Plan = Struct.new(:workspaces, :close_addresses, :launches, keyword_init: true)

  class ProjectConfig
    attr_reader :path, :name, :root, :launches

    def initialize(path:, name:, root:, launches:)
      @path = path
      @name = name
      @root = root
      @launches = launches
    end

    def self.load(path)
      abs_path = File.expand_path(path)
      raise ConfigError, "Config file not found: #{abs_path}" unless File.file?(abs_path)

      raw = YAML.safe_load(File.read(abs_path), permitted_classes: [], aliases: false)
      raise ConfigError, "Config root must be a YAML object" unless raw.is_a?(Hash)

      config_dir = File.dirname(abs_path)
      name = raw["name"]
      default_root = expand_root(raw["root"], config_dir) || config_dir
      windows = raw["windows"]
      raise ConfigError, "Config requires a windows array" unless windows.is_a?(Array)

      launches = []
      order = 0
      windows.each do |entry|
        parsed = parse_window_entry(entry, default_root)
        parsed.each do |launch|
          launch.order = order
          launches << launch
          order += 1
        end
      end

      if launches.empty?
        raise ConfigError, "Config has no launches. Add at least one window command."
      end

      new(path: abs_path, name: name, root: default_root, launches: launches)
    rescue Psych::SyntaxError => e
      raise ConfigError, "YAML syntax error: #{e.message}"
    end

    def workspace_ids
      launches.map(&:workspace).uniq.sort
    end

    def self.parse_window_entry(entry, default_root)
      unless entry.is_a?(Hash) && entry.size == 1
        raise ConfigError, "Each windows item must be a single-key object"
      end

      workspace_key, value = entry.first
      workspace = parse_workspace_id(workspace_key)

      case value
      when String
        [Launch.new(workspace: workspace, mode: :terminal, command: value, root: default_root)]
      when Hash
        parse_window_hash(workspace, value, default_root)
      else
        raise ConfigError, "Window #{workspace} must be a string or object"
      end
    end

    def self.parse_window_hash(workspace, value, default_root)
      window_root = expand_root(value["root"], default_root) || default_root

      if value.key?("panes")
        panes = value["panes"]
        raise ConfigError, "Window #{workspace} panes must be an array" unless panes.is_a?(Array)

        panes.map do |pane|
          parse_pane(workspace, pane, window_root)
        end
      elsif value.key?("app")
        [Launch.new(workspace: workspace, mode: :app, command: value["app"].to_s, root: window_root)]
      else
        raise ConfigError, "Window #{workspace} object must include panes or app"
      end
    end

    def self.parse_pane(workspace, pane, root)
      case pane
      when String
        Launch.new(workspace: workspace, mode: :terminal, command: pane, root: root)
      when Hash
        if pane.key?("app")
          Launch.new(workspace: workspace, mode: :app, command: pane["app"].to_s, root: root)
        else
          raise ConfigError, "Pane in workspace #{workspace} object must include app"
        end
      else
        raise ConfigError, "Pane in workspace #{workspace} must be a string or object"
      end
    end

    def self.parse_workspace_id(raw)
      str = raw.to_s
      raise ConfigError, "Workspace key must be numeric, got: #{raw.inspect}" unless /\A\d+\z/.match?(str)

      str.to_i
    end

    def self.expand_root(value, base)
      return nil if value.nil?

      File.expand_path(value.to_s, base)
    end
  end

  class Planner
    def initialize(config, clients)
      @config = config
      @clients = clients
    end

    def build
      workspaces = @config.workspace_ids
      close_addresses = @clients
        .select { |client| workspaces.include?(client.dig("workspace", "id")) }
        .map { |client| client["address"] }
        .compact

      launches = @config.launches.sort_by { |l| [l.workspace, l.order] }

      Plan.new(workspaces: workspaces, close_addresses: close_addresses, launches: launches)
    end
  end

  class ShellExecutor
    def run(*cmd)
      output, status = Open3.capture2e(*cmd)
      [status.success?, output]
    end
  end

  class Runner
    DEFAULT_DELAY_MS = 120
    DEFAULT_CLIENT_DETECT_TIMEOUT_MS = 1200

    def initialize(executor: ShellExecutor.new, io: $stdout, err: $stderr, delay_ms: DEFAULT_DELAY_MS, dry_run: false, client_detect_timeout_ms: DEFAULT_CLIENT_DETECT_TIMEOUT_MS)
      @executor = executor
      @io = io
      @err = err
      @delay_ms = delay_ms
      @dry_run = dry_run
      @client_detect_timeout_ms = client_detect_timeout_ms
    end

    def run(config)
      clients = fetch_clients
      plan = Planner.new(config, clients).build
      print_plan(config, plan)

      if @dry_run
        print_dry_run(plan)
        return 0
      end

      close_existing(plan)
      launch_all(plan)
      @io.puts "Done."
      0
    end

    def fetch_clients
      ok, out = @executor.run("hyprctl", "-j", "clients")
      raise RuntimeError, "Failed to query clients: #{out}" unless ok

      JSON.parse(out)
    rescue JSON::ParserError => e
      raise RuntimeError, "Invalid JSON from hyprctl clients: #{e.message}"
    end

    def close_existing(plan)
      plan.close_addresses.each do |address|
        ok, out = @executor.run("hyprctl", "dispatch", "closewindow", "address:#{address}")
        raise RuntimeError, "Failed to close window #{address}: #{out}" unless ok
      end
    end

    def launch_all(plan)
      plan.launches.each_with_index do |launch, idx|
        before_addresses = fetch_clients.map { |c| c["address"] }.compact
        command = render_launch_command(launch)
        ok, out = @executor.run("hyprctl", "dispatch", "exec", "[workspace #{launch.workspace} silent] #{command}")
        raise RuntimeError, "Failed to launch workspace #{launch.workspace} command '#{launch.command}': #{out}" unless ok

        enforce_workspace_for_new_clients(launch.workspace, before_addresses)

        sleep(@delay_ms.to_f / 1000.0) if idx < plan.launches.length - 1 && @delay_ms.positive?
      end
    end

    def render_launch_command(launch)
      return launch.command if launch.mode == :app

      script = "#{launch.command}; exec bash"
      "xdg-terminal-exec --dir=#{Shellwords.escape(launch.root)} -- bash -lc #{single_quote(script)}"
    end

    def enforce_workspace_for_new_clients(target_workspace, before_addresses)
      deadline = Time.now + (@client_detect_timeout_ms.to_f / 1000.0)
      new_clients = []

      loop do
        after_clients = fetch_clients
        new_clients = after_clients.select do |client|
          address = client["address"]
          address && !before_addresses.include?(address)
        end

        break if !new_clients.empty? || Time.now >= deadline

        sleep(0.1)
      end

      new_clients.each do |client|
        address = client["address"]
        next if client.dig("workspace", "id") == target_workspace

        ok, out = @executor.run("hyprctl", "dispatch", "movetoworkspacesilent", "#{target_workspace},address:#{address}")
        raise RuntimeError, "Failed moving #{address} to workspace #{target_workspace}: #{out}" unless ok
      end
    end

    def print_plan(config, plan)
      @io.puts "Project: #{config.name || File.basename(config.path)}"
      @io.puts "Config:  #{config.path}"
      @io.puts "Roots:   default=#{config.root}"
      @io.puts "Scope:   workspaces #{plan.workspaces.join(', ')}"
      @io.puts "Close:   #{plan.close_addresses.length} existing windows"
      @io.puts "Launch:  #{plan.launches.length} commands"
    end

    def print_dry_run(plan)
      @io.puts "-- dry run commands --"
      plan.close_addresses.each do |address|
        @io.puts "hyprctl dispatch closewindow address:#{address}"
      end
      plan.launches.each do |launch|
        cmd = render_launch_command(launch)
        @io.puts "hyprctl dispatch exec [workspace #{launch.workspace} silent] #{cmd}"
      end
    end

    def single_quote(str)
      "'#{str.gsub("'", %q('"'"'))}'"
    end
  end

  class CLI
    def self.run(argv)
      options = {
        dry_run: false,
        delay_ms: Runner::DEFAULT_DELAY_MS,
        project_config: nil
      }

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: hyprinator [options]"
        opts.on("-p", "--project-config PATH", "Path to layout YAML") { |v| options[:project_config] = v }
        opts.on("--dry-run", "Print actions without executing") { options[:dry_run] = true }
        opts.on("--delay-ms N", Integer, "Delay between launches (default: #{Runner::DEFAULT_DELAY_MS})") { |v| options[:delay_ms] = v }
        opts.on("-h", "--help", "Show help") do
          puts opts
          return 0
        end
      end

      parser.parse!(argv)

      config_path = options[:project_config] || argv.first || default_config_path
      raise ConfigError, "No config file found. Use -p PATH or create ./.tmuxinator.yml" unless config_path

      config = ProjectConfig.load(config_path)
      runner = Runner.new(delay_ms: options[:delay_ms], dry_run: options[:dry_run])
      runner.run(config)
    rescue OptionParser::InvalidOption, OptionParser::MissingArgument => e
      warn "Argument error: #{e.message}"
      warn "Run with --help for usage."
      2
    rescue Error => e
      warn "Error: #{e.message}"
      1
    end

    def self.default_config_path
      candidates = [
        File.join(Dir.pwd, ".tmuxinator.yml"),
        File.join(Dir.pwd, ".hyprinator.yml")
      ]
      candidates.find { |path| File.file?(path) }
    end
  end
end
