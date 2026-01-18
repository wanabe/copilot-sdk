# frozen_string_literal: true

require "socket"
require "timeout"
require "json"
require_relative "json_rpc_client"
require_relative "session"

module Copilot
  class Client
    attr_reader :options, :state

    def initialize(cli_path: nil, cwd: Dir.pwd, port: 0, use_stdio: nil, log_level: :info, auto_start: true, auto_restart: true, cli_url: nil, env: nil)
      # Validate mutually exclusive options
      if cli_url && (use_stdio || cli_path)
        raise ArgumentError, "cli_url is mutually exclusive with use_stdio and cli_path"
      end

      @actual_host = "localhost"
      @is_external_server = false
      if cli_url
        host, port_from_url = parse_cli_url(cli_url)
        @actual_host = host
        @actual_port = port_from_url
        @is_external_server = true
      else
        @actual_port = nil
      end

      default_cli = ENV.fetch("COPILOT_CLI_PATH", "copilot")
      resolved_cli_path = cli_path || default_cli
      resolved_use_stdio = use_stdio.nil? ? (cli_url ? false : true) : use_stdio

      @options = {
        cli_path: resolved_cli_path,
        cwd: cwd,
        port: port,
        use_stdio: resolved_use_stdio,
        log_level: log_level,
        auto_start: auto_start,
        auto_restart: auto_restart
      }
      @options[:cli_url] = cli_url if cli_url
      @options[:env] = env if env

      @process = nil
      @json_rpc_client = nil
      @state = "disconnected"
      @sessions = {}
      @sessions_mutex = Mutex.new

      # If a block is provided to `Client.new`, treat this as a lifecycle block:
      # start the client, yield it to the block, and ensure stop is called afterwards.
      if block_given?
        begin
          start
          yield(self)
        ensure
          begin
            stop
          rescue StandardError
            # swallow errors during teardown in block form
          end
        end
      end
    end

    def parse_cli_url(url)
      clean = url.gsub(%r{^https?://}, "")
      if clean =~ /^\d+$/
        port = clean.to_i
        raise ArgumentError, "Invalid port in cli_url: #{url}" if port <= 0 || port > 65_535

        return ["localhost", port]
      end

      parts = clean.split(":")
      raise ArgumentError, "Invalid cli_url format: #{url}" unless parts.length == 2

      host = parts[0].empty? ? "localhost" : parts[0]
      port = begin
        Integer(parts[1])
      rescue StandardError
        (raise ArgumentError, "Invalid port in cli_url: #{url}")
      end
      raise ArgumentError, "Invalid port in cli_url: #{url}" if port <= 0 || port > 65_535

      [host, port]
    end

    # Start the CLI server and connect (synchronous)
    def start
      return if @state == "connected"

      @state = "connecting"

      begin
        start_cli_server unless @is_external_server
        connect_to_server
        verify_protocol_version
        @state = "connected"
      rescue StandardError
        @state = "error"
        raise
      end
    end

    # Stop gracefully and return list of errors (array of hashes)
    def stop
      errors = []

      sessions_to_destroy = nil
      @sessions_mutex.synchronize do
        sessions_to_destroy = @sessions.values
        @sessions.clear
      end

      sessions_to_destroy.each do |session|
        session.destroy
      rescue StandardError => e
        errors << { "message" => "Failed to destroy session #{session.session_id}: #{e}" }
      end

      if @json_rpc_client
        @json_rpc_client.stop
        @json_rpc_client = nil
      end

      if @process && !@is_external_server
        begin
          @process.terminate
          Timeout.timeout(5) { @process.wait(1) }
        rescue Timeout::Error
          @process.kill
        ensure
          @process = nil
        end
      end

      @state = "disconnected"
      @actual_port = nil unless @is_external_server

      errors
    end

    # Force stop without graceful cleanup
    def force_stop
      @sessions_mutex.synchronize { @sessions.clear }

      if @json_rpc_client
        begin
          @json_rpc_client.stop
        rescue StandardError
          # ignore
        end
        @json_rpc_client = nil
      end

      if @process && !@is_external_server
        begin
          @process.kill
        rescue StandardError
          nil
        ensure
          @process = nil
        end
      end

      @state = "disconnected"
      @actual_port = nil unless @is_external_server
    end

    def create_session(config = {})
      start if !@json_rpc_client && @options[:auto_start]
      raise "Client not connected" unless @json_rpc_client

      cfg = config || {}

      tool_defs = []
      tools = cfg[:tools]
      tools&.each do |tool|
        definition = { "name" => tool.name, "description" => tool.description }
        definition["parameters"] = tool.parameters if tool.respond_to?(:parameters) && tool.parameters
        tool_defs << definition
      end

      payload = {}
      payload["model"] = cfg[:model] if cfg[:model]
      payload["sessionId"] = cfg[:session_id] if cfg[:session_id]
      payload["tools"] = tool_defs unless tool_defs.empty?
      payload["systemMessage"] = cfg[:system_message] if cfg[:system_message]
      payload["availableTools"] = cfg[:available_tools] if cfg[:available_tools]
      payload["excludedTools"] = cfg[:excluded_tools] if cfg[:excluded_tools]
      payload["requestPermission"] = true if cfg[:on_permission_request]
      payload["streaming"] = cfg[:streaming] unless cfg[:streaming].nil?
      payload["provider"] = convert_provider_to_wire_format(cfg[:provider]) if cfg[:provider]
      payload["mcpServers"] = cfg[:mcp_servers] if cfg[:mcp_servers]
      if cfg[:custom_agents]
        payload["customAgents"] = cfg[:custom_agents].map do |a|
          convert_custom_agent_to_wire_format(a)
        end
      end

      response = @json_rpc_client.request(method: "session.create", params: payload)

      session_id = response["sessionId"]
      session = Session.new(session_id, @json_rpc_client)
      session._register_tools(tools)
      session._register_permission_handler(cfg[:on_permission_request]) if cfg[:on_permission_request]

      @sessions_mutex.synchronize { @sessions[session_id] = session }

      if block_given?
        begin
          yield(session)
        ensure
          # ensure session removed and cleaned up
          @sessions_mutex.synchronize { @sessions.delete(session_id) }
          begin
            session.destroy
          rescue StandardError
            nil
          end
        end
      else
        session
      end
    end

    def resume_session(session_id, config = {})
      start if !@json_rpc_client && @options[:auto_start]
      raise "Client not connected" unless @json_rpc_client

      cfg = config || {}

      tool_defs = []
      tools = cfg[:tools]
      tools&.each do |tool|
        definition = { "name" => tool.name, "description" => tool.description }
        definition["parameters"] = tool.parameters if tool.respond_to?(:parameters) && tool.parameters
        tool_defs << definition
      end

      payload = { "sessionId" => session_id }
      payload["tools"] = tool_defs unless tool_defs.empty?
      payload["provider"] = convert_provider_to_wire_format(cfg[:provider]) if cfg[:provider]
      payload["streaming"] = cfg[:streaming] unless cfg[:streaming].nil?
      payload["requestPermission"] = true if cfg[:on_permission_request]
      payload["mcpServers"] = cfg[:mcp_servers] if cfg[:mcp_servers]
      if cfg[:custom_agents]
        payload["customAgents"] = cfg[:custom_agents].map do |a|
          convert_custom_agent_to_wire_format(a)
        end
      end

      response = @json_rpc_client.request(method: "session.resume", params: payload)

      resumed_session_id = response["sessionId"]
      session = Session.new(resumed_session_id, @json_rpc_client)
      session._register_tools(cfg[:tools])
      session._register_permission_handler(cfg[:on_permission_request]) if cfg[:on_permission_request]

      @sessions_mutex.synchronize { @sessions[resumed_session_id] = session }

      if block_given?
        begin
          yield(session)
        ensure
          @sessions_mutex.synchronize { @sessions.delete(resumed_session_id) }
          begin
            session.destroy
          rescue StandardError
            nil
          end
        end
      else
        session
      end
    end

    def ping(message = nil, timeout: 30)
      raise "Client not connected" unless @json_rpc_client

      @json_rpc_client.request(method: "ping", params: { "message" => message }, timeout: timeout)
    end

    private

    def verify_protocol_version
      expected = read_sdk_protocol_version

      ping_result = ping
      server_version = ping_result["protocolVersion"]

      if server_version.nil?
        raise "SDK protocol version mismatch: SDK expects version #{expected}, " \
              "but server does not report a protocol version. Please update your server to ensure compatibility."
      end

      return unless server_version != expected

      raise "SDK protocol version mismatch: SDK expects version #{expected}, " \
            "but server reports version #{server_version}. Please update your SDK or server to ensure compatibility."
    end

    def read_sdk_protocol_version
      path = File.expand_path("../../../sdk-protocol-version.json", __dir__)
      json = JSON.parse(File.read(path))
      json["version"]
    rescue StandardError
      nil
    end

    def convert_provider_to_wire_format(provider)
      wire = { "type" => provider[:type] }
      wire["baseUrl"] = provider[:base_url] if provider.key?(:base_url)
      wire["apiKey"] = provider[:api_key] if provider.key?(:api_key)
      wire["wireApi"] = provider[:wire_api] if provider.key?(:wire_api)
      wire["bearerToken"] = provider[:bearer_token] if provider.key?(:bearer_token)
      if provider.key?(:azure)
        azure_in = provider[:azure]
        azure_out = {}
        azure_out["apiVersion"] = azure_in[:api_version] if azure_in.key?(:api_version)
        wire["azure"] = azure_out unless azure_out.empty?
      end
      wire
    end

    def convert_custom_agent_to_wire_format(agent)
      wire = { "name" => agent[:name], "prompt" => agent[:prompt] }
      wire["displayName"] = agent[:display_name] if agent.key?(:display_name)
      wire["description"] = agent[:description] if agent.key?(:description)
      wire["tools"] = agent[:tools] if agent.key?(:tools)
      wire["mcpServers"] = agent[:mcp_servers] if agent.key?(:mcp_servers)
      wire["infer"] = agent[:infer] if agent.key?(:infer)
      wire
    end

    def start_cli_server
      cli_path = @options[:cli_path]
      args = [cli_path, "--server", "--log-level", @options[:log_level].to_s]

      args = ["node", cli_path] + args[1..] if cli_path.end_with?(".js")

      env = @options[:env]
      args = [env, *args] if env

      if @options[:use_stdio]
        args << "--stdio"
        # Use IO.popen to create a duplex stdio stream (matches the PoC). IO behaves as both stdin and stdout.
        io = IO.popen(args, "r+", chdir: @options[:cwd], err: $stderr)
        @process = ProcessWrapper.new(io, io, $stderr, nil)
        return
      end

      args += ["--port", @options[:port].to_s] if @options[:port]&.positive?

      # Use IO.popen to capture stdout (and merged stderr) when starting server in port mode.
      io = IO.popen(args, "r", chdir: @options[:cwd], err: :out)
      @process = ProcessWrapper.new(nil, io, nil, nil)

      # Wait for port announcement
      begin
        Timeout.timeout(10) do
          loop do
            line = stdout.gets
            raise "CLI process exited before announcing port" unless line

            if line =~ /listening on port (\d+)/i
              @actual_port = Integer(Regexp.last_match(1))
              break
            end
          end
        end
      rescue Timeout::Error
        raise "Timeout waiting for CLI server to start"
      end
    end

    def connect_to_server
      if @options[:use_stdio]
        connect_via_stdio
      else
        connect_via_tcp
      end
    end

    def connect_via_stdio
      raise "CLI process not started" unless @process

      @json_rpc_client = JsonRpcClient.new(io: @process, log_level: @options[:log_level].to_s)

      handle_notification = proc do |method, params|
        if method == "session.event"
          session_id = params["sessionId"]
          event = params["event"]
          @sessions_mutex.synchronize do
            session = @sessions[session_id]
            session&._dispatch_event(event)
          end
        end
      end

      @json_rpc_client.set_notification_handler(&handle_notification)
      @json_rpc_client.set_request_handler("tool.call", proc { |p| handle_tool_call_request(p) })
      @json_rpc_client.set_request_handler("permission.request", proc { |p| handle_permission_request(p) })

      @json_rpc_client.start
    end

    def connect_via_tcp
      raise "Server port not available" unless @actual_port

      tcp = TCPSocket.new(@actual_host, @actual_port)
      tcp.sync = true

      wrapper = SocketWrapper.new(tcp)
      @process = wrapper

      @json_rpc_client = JsonRpcClient.new(io: @process)

      handle_notification = proc do |method, params|
        if method == "session.event"
          session_id = params["sessionId"]
          event = params["event"]
          @sessions_mutex.synchronize do
            session = @sessions[session_id]
            session&._dispatch_event(event)
          end
        end
      end

      @json_rpc_client.set_notification_handler(&handle_notification)
      @json_rpc_client.set_request_handler("tool.call", proc { |p| handle_tool_call_request(p) })
      @json_rpc_client.set_request_handler("permission.request", proc { |p| handle_permission_request(p) })

      @json_rpc_client.start
    end

    def handle_permission_request(params)
      session_id = params["sessionId"]
      permission_request = params["permissionRequest"]

      raise ArgumentError, "invalid permission request payload" unless session_id && permission_request

      session = nil
      @sessions_mutex.synchronize { session = @sessions[session_id] }
      raise ArgumentError, "unknown session #{session_id}" unless session

      begin
        result = session._handle_permission_request(permission_request)
        { "result" => result }
      rescue StandardError
        { "result" => { "kind" => "denied-no-approval-rule-and-could-not-request-from-user" } }
      end
    end

    def handle_tool_call_request(params)
      session_id = params["sessionId"]
      tool_call_id = params["toolCallId"]
      tool_name = params["toolName"]

      raise ArgumentError, "invalid tool call payload" unless session_id && tool_call_id && tool_name

      session = nil
      @sessions_mutex.synchronize { session = @sessions[session_id] }
      raise ArgumentError, "unknown session #{session_id}" unless session

      handler = session._get_tool_handler(tool_name)
      return { "result" => build_unsupported_tool_result(tool_name) } unless handler

      arguments = params["arguments"]
      result = execute_tool_call(session_id, tool_call_id, tool_name, arguments, handler)

      { "result" => result }
    end

    def execute_tool_call(session_id, tool_call_id, tool_name, arguments, handler)
      invocation = {
        "session_id" => session_id,
        "tool_call_id" => tool_call_id,
        "tool_name" => tool_name,
        "arguments" => arguments
      }

      begin
        result = handler.call(invocation)
      rescue StandardError => e
        return {
          "textResultForLlm" => "Invoking this tool produced an error. Detailed information is not available.",
          "resultType" => "failure",
          "error" => e.to_s,
          "toolTelemetry" => {}
        }
      end

      if result.nil?
        return {
          "textResultForLlm" => "Tool returned no result.",
          "resultType" => "failure",
          "error" => "tool returned no result",
          "toolTelemetry" => {}
        }
      end

      normalize_tool_result(result)
    end

    def normalize_tool_result(result)
      return result if result.is_a?(Hash)
      return result.to_h if result.respond_to?(:to_h)

      result
    end

    def build_unsupported_tool_result(tool_name)
      {
        "textResultForLlm" => "Tool '#{tool_name}' is not supported.",
        "resultType" => "failure",
        "error" => "tool '#{tool_name}' not supported",
        "toolTelemetry" => {}
      }
    end

    # Helper wrappers for process/socket
    class ProcessWrapper
      attr_reader :stdin, :stdout, :stderr

      def initialize(stdin, stdout, stderr, wait_thr)
        @stdin = stdin
        @stdout = stdout
        @stderr = stderr
        @wait_thr = wait_thr
      end

      def pid
        if @wait_thr.respond_to?(:pid)
          @wait_thr.pid
        elsif @stdin.respond_to?(:pid)
          @stdin.pid
        elsif @stdout.respond_to?(:pid)
          @stdout.pid
        end
      end

      def terminate
        p = pid
        Process.kill("TERM", p) if p
      rescue StandardError
        nil
      end

      def kill
        p = pid
        Process.kill("KILL", p) if p
      rescue StandardError
        nil
      end

      def wait(timeout = nil)
        if @wait_thr.respond_to?(:join)
          @wait_thr.join(timeout)
        elsif pid
          begin
            if timeout
              Timeout.timeout(timeout) { Process.wait(pid) }
            else
              Process.wait(pid)
            end
          rescue StandardError
            nil
          end
        end
      end

      def write(str)
        @stdin&.write(str)
      rescue StandardError
        nil
      end

      def read(length)
        @stdout&.read(length)
      rescue StandardError
        nil
      end

      def flush
        @stdin&.flush
      rescue StandardError
        nil
      end

      def gets
        @stdout&.gets
      rescue StandardError
        nil
      end
    end

    class SocketWrapper
      attr_reader :stdin, :stdout, :stderr

      def initialize(socket)
        @socket = socket
        @stdin = socket
        @stdout = socket
        @stderr = nil
      end

      def terminate
        @socket.close
      rescue StandardError
        nil
      end

      def kill
        terminate
      end

      def wait(_timeout = nil)
        # no-op
      end
    end
  end
end
