# frozen_string_literal: true

require "socket"
require "json"
require "copilot/json_rpc_client"

RSpec.describe Copilot::JsonRpcClient do
  it "sends a request and receives a response" do
    # Create a connected pair of sockets for client/server
    s1, s2 = Socket.pair(:UNIX, :STREAM, 0)

    server_socket = s1
    client_socket = s2

    begin
      # Start a simple mock server in a thread
      received = nil
      server_thread = Thread.new do
        # Read headers
        headers = []
        while (line = server_socket.gets)
          line = line.chomp
          break if line.strip.empty?

          headers << line
        end

        header_text = headers.join("\n")
        m = header_text.match(/Content-Length:\s*(\d+)/i)
        expect(m).not_to be_nil
        len = m[1].to_i
        body = server_socket.read(len)
        received = JSON.parse(body)

        # Reply with a framed response
        response = {
          "jsonrpc" => "2.0", "id" => received["id"],
          "result" => { "serverName" => "test", "serverVersion" => "0.0.1" }
        }
        content = JSON.generate(response)
        server_socket.write("Content-Length: #{content.bytesize}\r\n\r\n")
        server_socket.write(content)
        server_socket.flush
      end

      client = Copilot::JsonRpcClient.new(client_socket)
      client.start

      # Send initialize request and expect the response back
      result = client.request("initialize", { "client_name" => "ruby-test" }, timeout: 2)

      expect(result).to be_a(Hash)
      expect(result["serverName"]).to eq("test")
      expect(result["serverVersion"]).to eq("0.0.1")

      server_thread.join(1.0)
      expect(received).not_to be_nil
      expect(received["method"]).to eq("initialize")
      expect(received["params"]["client_name"]).to eq("ruby-test")

      client.stop
    ensure
      begin
        server_socket.close
      rescue StandardError
        nil
      end
      begin
        client_socket.close
      rescue StandardError
        nil
      end
    end
  end
end
