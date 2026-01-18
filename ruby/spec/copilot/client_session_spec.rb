# frozen_string_literal: true

require "copilot/client"
require "copilot/session"

RSpec.describe Copilot::Client do
  let(:client) { described_class.new(auto_start: false) }
  let(:json_rpc) { double("JsonRpcClient") }

  before do
    client.instance_variable_set(:@json_rpc_client, json_rpc)
  end

  describe "#create_session" do
    it "creates a Session and registers it" do
      allow(json_rpc).to receive(:request).with("session.create", anything).and_return({ "sessionId" => "s123" })
      sess = client.create_session({})
      expect(sess).to be_a(Copilot::Session)
      # ensure client stored the session
      s = nil
      client.instance_variable_get(:@sessions_mutex).synchronize { s = client.instance_variable_get(:@sessions)["s123"] }
      expect(s).to be(sess)
    end

    it "registers permission handler if provided" do
      allow(json_rpc).to receive(:request).and_return({ "sessionId" => "s2" })
      handler = proc { |r, ctx| { "kind" => "granted" } }
      sess = client.create_session(on_permission_request: handler)
      # permission handler should be callable via session._handle_permission_request
      res = sess._handle_permission_request({})
      expect(res["kind"]).to eq("granted")
    end
  end

  describe "#resume_session" do
    it "resumes and returns a Session" do
      allow(json_rpc).to receive(:request).with("session.resume", anything).and_return({ "sessionId" => "s-resume" })
      sess = client.resume_session("s-resume")
      expect(sess).to be_a(Copilot::Session)
      s = nil
      client.instance_variable_get(:@sessions_mutex).synchronize { s = client.instance_variable_get(:@sessions)["s-resume"] }
      expect(s).to be(sess)
    end
  end
end
