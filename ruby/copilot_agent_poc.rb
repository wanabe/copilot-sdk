#!/usr/bin/env ruby
# Minimal PoC for GitHub Copilot Agent SDK in Ruby
# Uses standard library only (open3, json)

require 'open3'
require 'json'

class CopilotAgentClient
  DEFAULT_AGENT = ENV.fetch('COPILOT_AGENT_PATH', 'copilot-agent')

  def initialize(agent_path: DEFAULT_AGENT)
    @agent_path = agent_path
    @stdin = @stdout = @stderr = nil
    @wait_thr = nil
  end

  # Start the copilot-agent subprocess
  def start
    @stdin, @stdout, @stderr, @wait_thr = Open3.popen3(@agent_path)

    # Start a thread to forward stderr output to STDERR for debugging
    @stderr_thread = Thread.new do
      begin
        @stderr.each_line do |line|
          warn "[copilot-agent stderr] #{line.chomp}"
        end
      rescue IOError
        # stream closed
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
    @stdin.puts(json)
    @stdin.flush
  end

  # Read the first JSON response line from stdout, parse and return it
  def read_response(timeout: 5)
    deadline = Time.now + timeout
    buffer = ''

    # Read line-by-line until we get valid JSON or timeout
    while Time.now < deadline
      if (line = @stdout.gets)
        line = line.strip
        begin
          parsed = JSON.parse(line)
          return parsed
        rescue JSON::ParserError
          # If the line isn't a complete JSON object, accumulate and retry
          buffer << line
          begin
            parsed = JSON.parse(buffer)
            return parsed
          rescue JSON::ParserError
            next
          end
        end
      else
        sleep 0.05
      end
    end

    raise "Timed out waiting for response from #{@agent_path}"
  end

  # Close IO and terminate process gracefully
  def close
    begin
      @stdin.close unless @stdin.closed?
    rescue IOError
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
  end
end

# If executed directly, run the PoC
if __FILE__ == $0
  client = CopilotAgentClient.new

  begin
    puts "Starting copilot-agent (path: #{client.instance_variable_get(:@agent_path)})..."
    client.start

    puts 'Sending initialize request...'
    client.send_initialize

    puts 'Waiting for response...'
    response = client.read_response

    puts 'Received response:'
    puts JSON.pretty_generate(response)
  rescue => e
    warn "Error: #{e.message}"
    warn e.backtrace.join("\n")
  ensure
    client.close
    puts 'Exited.'
  end
end
