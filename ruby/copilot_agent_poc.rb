#!/usr/bin/env ruby
# Minimal procedural PoC for GitHub Copilot Agent SDK in Ruby
# - Strict LSP (Content-Length) framing
# - No env vars; use hardcoded defaults
# - Standard library only: json

require 'json'

COPILOT = 'copilot'
MODEL = 'gpt-5-mini'
TIMEOUT = 5

# Send a single initialize JSON-RPC request using Content-Length framing
def send_initialize(io)
  req = { jsonrpc: '2.0', id: 1, method: 'initialize', params: { client_name: 'ruby-sdk-poc', client_version: '0.1.0', capabilities: {} } }
  json = JSON.generate(req)
  io.write("Content-Length: #{json.bytesize}\r\n\r\n#{json}")
  io.flush
end

# Strict LSP reader: read headers until blank line, require Content-Length, then read the body
def receive_response(io, timeout)
  deadline = Time.now + timeout
  headers = []

  while Time.now < deadline
    ready = IO.select([io], nil, nil, [deadline - Time.now, 0].max)
    break unless ready

    while (line = io.gets)
      line = line.chomp
      if line.strip.empty?
        header_text = headers.join("\n")
        if (m = header_text.match(/Content-Length:\s*(\d+)/i))
          len = m[1].to_i
          body = io.read(len)
          begin
            return JSON.parse(body)
          rescue JSON::ParserError
            warn "Failed to parse framed JSON response"
            return nil
          end
        end
        headers = []
        break
      else
        headers << line
      end
    end
  end

  nil
end

# Run PoC using IO.popen and a dedicated stderr pipe
IO.popen([COPILOT, '--server', '--stdio', '--model', MODEL], 'r+', err: $stderr) do |io|
  puts "Starting copilot (path: #{COPILOT})..."
  send_initialize(io)
  puts "Waiting for response (#{TIMEOUT}s)..."
  resp = receive_response(io, TIMEOUT)
  if resp
    puts JSON.pretty_generate(resp)
  else
    puts "No JSON response within #{TIMEOUT}s"
  end
ensure
  begin
    Process.kill('TERM', io.pid) rescue nil
    Process.waitpid(io.pid) rescue nil
  rescue StandardError
  end
end
