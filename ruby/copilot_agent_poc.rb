#!/usr/bin/env ruby
# frozen_string_literal: true

# Minimal procedural PoC for GitHub Copilot Agent SDK in Ruby
# - Strict LSP (Content-Length) framing
# - No env vars; use hardcoded defaults
# - Standard library only: json

require "json"
require_relative "lib/copilot/json_rpc_client"

COPILOT = "copilot"
MODEL = "gpt-5-mini"
TIMEOUT = 5

# Run PoC using IO.popen and Copilot::JsonRpcClient
IO.popen([COPILOT, "--server", "--stdio", "--model", MODEL], "r+", err: $stderr) do |io|
  puts "Starting copilot (path: #{COPILOT})..."

  client = Copilot::JsonRpcClient.new(io)
  client.start

  begin
    puts "Sending initialize request and waiting for response (#{TIMEOUT}s)..."
    resp = client.request(
      "initialize",
      { "client_name" => "ruby-sdk-poc", "client_version" => "0.1.0", "capabilities" => {} },
      timeout: TIMEOUT,
    )
    puts JSON.pretty_generate(resp)
  rescue Copilot::JsonRpcError => e
    warn "JSON-RPC error: #{e.message}"
  rescue Timeout::Error => e
    warn "Timed out waiting for response: #{e.message}"
  ensure
    client.stop
  end
ensure
  begin
    begin
      Process.kill("TERM", io.pid)
    rescue StandardError
      nil
    end
    begin
      Process.waitpid(io.pid)
    rescue StandardError
      nil
    end
  rescue StandardError
  end
end
