# frozen_string_literal: true

require "json"
require "securerandom"
require "timeout"
require "logger"

module Copilot
  # Minimal JSON-RPC 2.0 client for stdio transport
  # Ruby-idiomatic improvements over a direct translation:
  # - read loop ignores non-LSP lines instead of stopping
  # - provides `start`, `stop`, `close`, and `started?` helpers
  # - safe thread handling and a simple `pending_count` inspector
  class JsonRpcError < StandardError
    attr_reader :code, :data

    def initialize(code, message, data = nil)
      @code = code
      @data = data
      super("JSON-RPC Error #{code}: #{message}")
    end
  end

  class JsonRpcClient
    attr_reader :pending_count

    def initialize(*args, io: nil, log_level: :info)
      # Accept either positional `io` (legacy) or keyword `io:` for compatibility with tests
      io = args[0] if io.nil? && args.length > 0
      @io = io
      @running = false
      @read_thread = nil
      @logger = Logger.new($stderr, level: log_level)

      @write_mutex = Mutex.new

      @pending_requests = {}
      @pending_mutex = Mutex.new

      @notification_handler = nil
      @request_handlers = {}

      @pending_count = 0
    end

    # Start background reader thread
    def start
      return if started?

      @running = true
      @read_thread = Thread.new { read_loop }
    end

    def started?
      @running
    end

    # Stop and join reader thread
    def stop
      @running = false
      return unless @read_thread&.alive?

      @read_thread.join(1.0)
    end

    # Close the client and underlying IO
    def close
      stop
      begin
        @io.close
      rescue StandardError
        nil
      end
    end

    # Send a request and wait for response (synchronous). Raises JsonRpcError if server returned error.
    def request(*args, **kwargs)
      # Support both legacy positional args (method, params, timeout)
      # and keyword args (method:, params:, timeout:)
      method = nil
      params = nil
      timeout = nil

      if args.length > 0
        method = args[0]
        params = args[1] if args.length > 1
        timeout = args[2] if args.length > 2
      end

      method = kwargs[:method] if kwargs.key?(:method)
      params = kwargs.key?(:params) ? kwargs[:params] : (params || {})
      timeout = kwargs.key?(:timeout) ? kwargs[:timeout] : (timeout || 30)

      raise "JsonRpcClient not started" unless started?

      id = SecureRandom.uuid

      mutex = Mutex.new
      cond = ConditionVariable.new
      entry = { mutex: mutex, cond: cond, result: nil, error: nil }

      @pending_mutex.synchronize do
        @pending_requests[id] = entry
        @pending_count += 1
      end

      message = { jsonrpc: "2.0", id: id, method: method, params: params || {} }
      send_message(message)

      # Wait for response
      mutex.synchronize do
        start_time = Time.now
        while entry[:result].nil? && entry[:error].nil?
          remaining = timeout - (Time.now - start_time)
          raise Timeout::Error, "JSON-RPC request timed out" if remaining <= 0

          cond.wait(mutex, remaining)
        end
      end

      @pending_mutex.synchronize do
        @pending_requests.delete(id)
        @pending_count -= 1
      end

      raise entry[:error] if entry[:error]

      entry[:result]
    end

    # Send a notification (no response expected)
    def notify(*args, **kwargs)
      # Support both notify(method, params) and notify(method: ..., params: ...)
      method = nil
      params = nil
      if args.length > 0
        method = args[0]
        params = args[1] if args.length > 1
      end
      method = kwargs[:method] if kwargs.key?(:method)
      params = kwargs.key?(:params) ? kwargs[:params] : (params || {})

      message = { jsonrpc: "2.0", method: method, params: params || {} }
      send_message(message)
      nil
    end

    # Set a handler for notifications from the server. Handler receives (method, params)
    def set_notification_handler(&block)
      @notification_handler = block
    end

    # Register or remove a request handler (for incoming requests from server)
    # handler is a Proc that accepts params hash and returns a hash result (or raises JsonRpcError)
    def set_request_handler(method, handler = nil)
      if handler.nil?
        @request_handlers.delete(method)
      else
        @request_handlers[method] = handler
      end
    end

    private

    def send_message(message)
      content = JSON.generate(message)
      bytesize = content.bytesize
      header = "Content-Length: #{bytesize}\r\n\r\n"
      @logger.debug("Sending JSON-RPC message: #{message.inspect}")

      @write_mutex.synchronize do
        @io.write(header)
        @io.write(content)
        @io.flush
      end
    end

    # Read loop runs in background thread
    def read_loop
      while @running
        begin
          message = read_message
          next unless message

          handle_message(message)
        rescue StandardError => e
          warn "JsonRpcClient read loop error: #{e.class}: #{e.message}" if @running
          break
        end
      end
    end

    # Read a single framed message (blocking). Returns parsed hash or nil if closed
    def read_message
      # Read header lines until blank line
      headers = []
      while (line = @io.gets)
        line = line.chomp
        break if line.strip.empty?

        headers << line
      end

      # If no headers were read and not running, consider stream closed
      return nil if headers.empty? && !@running

      header_text = headers.join("\n")
      m = header_text.match(/Content-Length:\s*(\d+)/i)
      unless m
        # ignore non-LSP message and continue reading
        return nil
      end

      len = m[1].to_i
      body = @io.read(len)
      return nil unless body

      JSON.parse(body)
    end

    def handle_message(message)
      @logger.debug("Received JSON-RPC message: #{message.inspect}")
      # Response to our request (has id)
      if message.key?("id") && (message.key?("result") || message.key?("error"))
        id = message["id"]
        entry = nil
        @pending_mutex.synchronize { entry = @pending_requests[id] }
        if entry
          entry[:mutex].synchronize do
            if message.key?("error")
              err = message["error"]
              entry[:error] = JsonRpcError.new(err["code"] || -1, err["message"] || "Unknown", err["data"])
            else
              entry[:result] = message["result"]
            end
            entry[:cond].signal
          end
        end
        return
      end

      # Notification from server (no id)
      if message.key?("method") && !message.key?("id")
        if @notification_handler
          Thread.new { @notification_handler.call(message["method"], message.fetch("params", {})) }
        end
        return
      end

      # Incoming request from server (method + id)
      return unless message.key?("method") && message.key?("id")

      method = message["method"]
      handler = @request_handlers[method]
      if handler.nil?
        send_error_response(message["id"], -32_601, "Method not found: #{method}", nil)
        return
      end

      Thread.new do
        params = message.fetch("params", {})
        result = handler.call(params)
        result = {} if result.nil?
        raise StandardError, "Request handler must return a Hash" unless result.is_a?(Hash)

        send_response(message["id"], result)
      rescue JsonRpcError => e
        send_error_response(message["id"], e.code, e.message, e.data)
      rescue StandardError => e
        send_error_response(message["id"], -32_603, e.message, nil)
      end

      nil
    end

    def send_response(request_id, result)
      response = { jsonrpc: "2.0", id: request_id, result: result }
      send_message(response)
    end

    def send_error_response(request_id, code, message, data = nil)
      error = { code: code, message: message, data: data }
      response = { jsonrpc: "2.0", id: request_id, error: error }
      send_message(response)
    end
  end
end
