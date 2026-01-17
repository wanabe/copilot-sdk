#!/usr/bin/env ruby
# Minimal PoC for GitHub Copilot Agent SDK in Ruby
# Uses standard library only (open3, json)

require 'open3'
require 'json'
require 'timeout'
require 'optparse'
require 'thread'

$stdout.sync = true

class CopilotAgentClient
  DEFAULT_AGENT = ENV.fetch('COPILOT_PATH', 'copilot')
  DEFAULT_TIMEOUT = ENV.fetch('COPILOT_TIMEOUT', '5').to_f

  def initialize(agent_path: DEFAULT_AGENT)
    @agent_path = agent_path
    @stdin = @stdout = @stderr = nil
    @wait_thr = nil
    @stderr_buffer = []
    @stdout_buffer = []
    @json_response = nil

    # Synchronization for waiting on parsed JSON responses from stdout thread
    @response_mutex = Mutex.new
    @response_cv = ConditionVariable.new
  end

  # Start the copilot subprocess
  def start
    begin
      @stdin, @stdout, @stderr, @wait_thr = Open3.popen3(@agent_path, "--server", "--model", "gpt-5-mini", "--stdio")
    rescue Errno::ENOENT => e
      raise "Failed to start #{@agent_path}: #{e.message}"
    end
    @stdin.sync = true
    @stdout.sync = true
    @stderr.sync = true

    # Start a thread to forward stderr output to STDERR for debugging
    if @stderr
      @stderr_thread = Thread.new do
        begin
          @stderr.each_line do |line|
            line = line.chomp
            warn "[copilot stderr] #{line}"
            @stderr_buffer << line
          end
        rescue IOError
          # stream closed
        end
      end
    end

  end

  # Send a JSON-RPC 2.0 initialize request (newline-delimited JSON)
  def send_initialize
    request = {
      jsonrpc: '2.0',
      id: 1,
      method: 'initialize',
      params: {
        client_name: 'ruby-sdk-poc',
        client_version: '0.1.0',
        capabilities: {}
      }
    }

    json = JSON.generate(request)

    # Write using Content-Length framing (LSP / stdio JSON-RPC)
    payload = "Content-Length: #{json.bytesize}\r\n\r\n#{json}"
    @stdin.write(payload)
    @stdin.flush
    puts "[copilot stdin] #{payload.lines.map(&:chomp).join(' | ')}"
    $stdout.flush
  end

  # Start a background stdout reader that captures subsequent stdout messages
  # This is started after the initial synchronous receive to avoid racing.
  def start_continuous_stdout_reader
    return if @stdout_thread && @stdout_thread.alive?
    return unless @stdout

    @stdout_thread = Thread.new do
      begin
        while (line = @stdout.gets)
          line = line.chomp
          puts "[copilot stdout] #{line}"
          $stdout.flush
          @stdout_buffer << line

          # Content-Length framed body
          if (m = line.match(/^Content-Length:\s*(\d+)/i))
            len = m[1].to_i
            # consume headers until blank separator
            while (h = @stdout.gets)
              break if h.strip.empty?
            end

            body = @stdout.read(len)
            @stdout_buffer << body if body
            if body
              begin
                parsed = JSON.parse(body)
                @response_mutex.synchronize do
                  @json_response = parsed
                  @response_cv.signal
                end
              rescue JSON::ParserError
                warn "Failed to parse JSON body in continuous reader"
              end
            end
          else
            s = line.strip
            if s.start_with?('{')
              begin
                parsed = JSON.parse(s)
                @response_mutex.synchronize do
                  @json_response = parsed
                  @response_cv.signal
                end
              rescue JSON::ParserError
                # ignore
              end
            end
          end
        end
      rescue IOError
        # stream closed
      end
    end
  end

  # Try to read a response synchronously from stdout using LSP Content-Length framing
  def receive_response_direct(timeout: 5)
    deadline = Time.now + timeout
    header_lines = []

    while Time.now < deadline
      ready = IO.select([@stdout], nil, nil, [deadline - Time.now, 0].max)
      break unless ready

      # Read header lines until blank separator
      while (line = @stdout.gets)
        line = line.chomp
        @stdout_buffer << line

        # Fast path: if this line *is* JSON, try to parse immediately
        s = line.strip
        if s.start_with?('{')
          begin
            return JSON.parse(s)
          rescue JSON::ParserError
            # fall through to header accumulation
          end
        end

        if line.strip.empty?
          # parse headers
          headers = header_lines.join("\n")
          if (m = headers.match(/Content-Length:\s*(\d+)/i))
            len = m[1].to_i
            body = @stdout.read(len)
            @stdout_buffer << body if body
            if body
              begin
                return JSON.parse(body)
              rescue JSON::ParserError
                warn "Failed to parse JSON body in direct reader"
                return nil
              end
            end
          else
            # Fallback: if header_lines themselves contain a JSON object
            joined = header_lines.join("\n").strip
            if joined.start_with?('{')
              begin
                return JSON.parse(joined)
              rescue JSON::ParserError
                # continue
              end
            end
          end

          header_lines = []
          break
        else
          header_lines << line
        end
      end
    end

    nil
  end

  # Read the first JSON response line from stdout, parse and return it
  def read_response(timeout: 5)
    # First try a direct synchronous read (avoids thread timing races)
    if timeout && (direct = receive_response_direct(timeout: timeout))
      return direct
    end

    if timeout.nil?
      warn "#{Time.now}: Waiting indefinitely for JSON response..."
      @response_mutex.synchronize do
        while @json_response.nil?
          @response_cv.wait(@response_mutex)
        end
        return @json_response
      end
    end

    warn "#{Time.now}: Waiting up to #{timeout}s for JSON response..."
    deadline = Time.now + timeout
    @response_mutex.synchronize do
      # If already parsed, return immediately
      return @json_response if @json_response

      while Time.now < deadline
        remaining = deadline - Time.now
        @response_cv.wait(@response_mutex, remaining)
        return @json_response if @json_response
      end

      # final short grace period to catch responses that arrive right after timeout
      unless @json_response
        @response_cv.wait(@response_mutex, 2.0)
      end

      return @json_response
    end

    # If we still don't have a parsed JSON response, try to assemble and parse
    # any captured stdout lines as a last resort (handles cases where multi-line
    # JSON arrived but wasn't fully parsed by the stdout thread before timeout).
    text = @stdout_buffer.join("\n")
    if (start_idx = text.index('{')) && (end_idx = text.rindex('}')) && end_idx > start_idx
      candidate = text[start_idx..end_idx]
      begin
        parsed = JSON.parse(candidate)
        return parsed
      rescue JSON::ParserError
        # couldn't parse the assembled buffer
      end
    end

    nil
  end

  # Close IO and terminate process gracefully
  def close
    if @stdin
      begin
        @stdin.close unless @stdin.closed?
      rescue IOError
      end
    end

    if @wait_thr && @wait_thr.alive?
      begin
        pid = @wait_thr.pid
        Process.kill('TERM', pid)
        Timeout.timeout(2) { Process.waitpid(pid) }
      rescue StandardError
        begin
          Process.kill('KILL', pid) rescue nil
        rescue StandardError
        end
      end
    end

    @stderr_thread.join if @stderr_thread && @stderr_thread.alive?
    @stdout_thread.join if @stdout_thread && @stdout_thread.alive?
  end
end

# If executed directly, run the PoC
if __FILE__ == $0
  options = {}
  OptionParser.new do |opts|
    opts.banner = "Usage: ruby ruby/copilot_agent_poc.rb [options]"

    opts.on("--path PATH", "Path to copilot binary (overrides COPILOT_PATH)") { |v| options[:path] = v }
    opts.on("--timeout SECS", Float, "Timeout in seconds to wait for a JSON response (default ENV COPILOT_TIMEOUT or #{CopilotAgentClient::DEFAULT_TIMEOUT})") { |v| options[:timeout] = v }
    opts.on("--wait", "Wait indefinitely for a JSON response (no timeout)") { options[:wait] = true }
    opts.on("-h", "--help", "Prints this help") { puts opts; exit }
  end.parse!

  agent_path = options[:path] || CopilotAgentClient::DEFAULT_AGENT
  timeout = if options.key?(:timeout)
    options[:timeout]
  elsif options[:wait]
    nil
  end

  client = CopilotAgentClient.new(agent_path: agent_path)

  begin
    puts "Starting copilot (path: #{client.instance_variable_get(:@agent_path)})..."
    client.start

    puts 'Sending initialize request...'
    client.send_initialize

    # Try direct synchronous receive first to avoid races with any background readers
    puts "Waiting for response (timeout: #{timeout}s)..."
    response = nil
    if timeout.nil?
      # wait indefinitely by using read_response with nil
      response = client.read_response(timeout: nil)
    else
      response = client.receive_response_direct(timeout: timeout)
      # If direct receive did not return a response, start the continuous reader and wait using the condition variable
      if response.nil?
        client.start_continuous_stdout_reader
        response = client.read_response(timeout: timeout)
      end
    end

    if response
      puts 'Received response:'
      puts JSON.pretty_generate(response)
    else
      puts "No JSON response received within timeout (#{timeout}s) from #{client.instance_variable_get(:@agent_path)}."

      stdout_lines = client.instance_variable_get(:@stdout_buffer)
      unless stdout_lines.empty?
        puts 'Stdout output:'
        puts stdout_lines.join("\n")
      end

      stderr_lines = client.instance_variable_get(:@stderr_buffer)
      unless stderr_lines.empty?
        puts 'Stderr output:'
        puts stderr_lines.join("\n")
      end
    end
  rescue => e
    warn "Error: #{e.message}"
    warn e.backtrace.join("\n")
  ensure
    client.close
    puts 'Exited.'
  end
end
