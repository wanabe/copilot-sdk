# frozen_string_literal: true

require "json"
require "copilot/client"

RSpec.describe Copilot::Client do
  let(:client) { described_class.new }

  describe "#initialize" do
    it "sets defaults" do
      c = described_class.new
      expect(c.options[:cli_path]).to be_a(String)
      expect(c.state).to eq("disconnected")
    end

    it "raises when cli_url conflicts with use_stdio/cli_path" do
      expect { described_class.new(cli_url: "1234", use_stdio: true) }.to raise_error(ArgumentError)
      expect { described_class.new(cli_url: "1234", cli_path: "x") }.to raise_error(ArgumentError)
    end
  end

  describe "#parse_cli_url" do
    it "parses numeric port" do
      expect(subject.parse_cli_url("1234")).to eq(["localhost", 1234])
    end

    it "parses host:port" do
      expect(subject.parse_cli_url("example.com:4321")).to eq(["example.com", 4321])
    end

    it "raises for invalid values" do
      expect { subject.parse_cli_url("foo") }.to raise_error(ArgumentError)
      expect { subject.parse_cli_url("host:notaport") }.to raise_error(ArgumentError)
      expect { subject.parse_cli_url("70000") }.to raise_error(ArgumentError)
    end
  end

  describe "#ping" do
    it "raises when not connected" do
      expect { client.ping }.to raise_error(/Client not connected/)
    end

    it "delegates to json rpc client" do
      fake = double("JsonRpcClient")
      allow(fake).to receive(:request)
        .with(method: "ping", params: hash_including("message" => nil), timeout: 30)
        .and_return({ "protocolVersion" => "1.2.3" })

      client.instance_variable_set(:@json_rpc_client, fake)
      expect(client.ping).to eq({ "protocolVersion" => "1.2.3" })
    end
  end

  describe "#read_sdk_protocol_version" do
    it "reads the version file or returns nil" do
      v = client.send(:read_sdk_protocol_version)
      expect([String, Integer, NilClass]).to include(v.class)
    end
  end

  describe "converters" do
    it "convert_provider_to_wire_format includes expected fields" do
      provider = {
        type: :openai,
        base_url: "https://api",
        api_key: "k",
        wire_api: "v",
        bearer_token: "t",
        azure: { api_version: "v1" }
      }
      out = client.send(:convert_provider_to_wire_format, provider)
      expect(out["type"]).to eq(:openai)
      expect(out["baseUrl"]).to eq("https://api")
      expect(out["azure"]).to include("apiVersion" => "v1")
    end

    it "convert_custom_agent_to_wire_format maps fields" do
      agent = {
        name: "a",
        prompt: "p",
        display_name: "d",
        description: "desc",
        tools: [],
        mcp_servers: [],
        infer: true
      }
      out = client.send(:convert_custom_agent_to_wire_format, agent)
      expect(out["name"]).to eq("a")
      expect(out["prompt"]).to eq("p")
      expect(out["displayName"]).to eq("d")
    end
  end

  describe "#normalize_tool_result" do
    it "returns hash unchanged" do
      h = { "a" => 1 }
      expect(client.send(:normalize_tool_result, h)).to equal(h)
    end

    it "converts objects that respond to to_h" do
      obj = double("to_h_obj", to_h: { "x" => 1 })
      expect(client.send(:normalize_tool_result, obj)).to eq({ "x" => 1 })
    end
  end

  describe "#build_unsupported_tool_result" do
    it "returns a failure shaped result" do
      out = client.send(:build_unsupported_tool_result, "foo")
      expect(out["error"]).to match(/foo/)
      expect(out["resultType"]).to eq("failure")
    end
  end

  describe "#create_session" do
    let(:client) { described_class.new(auto_start: false) }
    let(:json_rpc) { double("JsonRpcClient") }

    before do
      client.instance_variable_set(:@json_rpc_client, json_rpc)
    end

    it "creates a Session and registers it" do
      allow(json_rpc).to receive(:request).with(method: "session.create", params: anything).and_return({ "sessionId" => "s123" })
      sess = client.create_session({})
      expect(sess).to be_a(Copilot::Session)
      s = nil
      client.instance_variable_get(:@sessions_mutex).synchronize { s = client.instance_variable_get(:@sessions)["s123"] }
      expect(s).to be(sess)
    end

    it "registers permission handler if provided" do
      allow(json_rpc).to receive(:request).and_return({ "sessionId" => "s2" })
      handler = proc { |r, ctx| { "kind" => "granted" } }
      sess = client.create_session(on_permission_request: handler)
      res = sess._handle_permission_request({})
      expect(res["kind"]).to eq("granted")
    end
  end

  describe "#resume_session" do
    let(:client) { described_class.new(auto_start: false) }
    let(:json_rpc) { double("JsonRpcClient") }

    before do
      client.instance_variable_set(:@json_rpc_client, json_rpc)
    end

    it "resumes and returns a Session" do
      allow(json_rpc).to receive(:request).with(method: "session.resume", params: anything).and_return({ "sessionId" => "s-resume" })
      sess = client.resume_session("s-resume")
      expect(sess).to be_a(Copilot::Session)
      s = nil
      client.instance_variable_get(:@sessions_mutex).synchronize { s = client.instance_variable_get(:@sessions)["s-resume"] }
      expect(s).to be(sess)
    end
  end
end
