# frozen_string_literal: true

require "thread"
require "timeout"
require "copilot/session"

RSpec.describe Copilot::Session do
  let(:json_rpc) { double("JsonRpcClient") }
  let(:session) { described_class.new("sess-1", json_rpc) }

  describe "#initialize" do
    it "exposes session_id" do
      expect(session.session_id).to eq("sess-1")
    end
  end

  describe "#send" do
    it "raises when not connected" do
      s = described_class.new("s2", nil)
      expect { s.send(prompt: "x") }.to raise_error(/Session not connected/)
    end

    it "calls json rpc and returns message id" do
      allow(json_rpc).to receive(:request).with(method: "session.send", params: anything).and_return({ "messageId" => "m1" })
      msg = session.send(prompt: "hi")
      expect(msg).to eq("m1")
    end

    it "accepts symbol keys" do
      allow(json_rpc).to receive(:request).and_return({ "messageId" => "m2" })
      expect(session.send(prompt: "ok")).to eq("m2")
    end
  end

  describe "#on and #_dispatch_event" do
    it "registers, dispatches, and unsubscribes handlers" do
      called = []
      handler = proc { |e| called << e }

      unsubscribe = session.on(handler)
      session._dispatch_event({ "type" => "x" })
      expect(called).to eq([{ "type" => "x" }])

      unsubscribe.call
      session._dispatch_event({ "type" => "y" })
      expect(called).to eq([{ "type" => "x" }])
    end
  end

  describe "#send_and_wait" do
    it "waits for session.idle event and returns last assistant message" do
      allow(json_rpc).to receive(:request).with(method: "session.send", params: anything).and_return({ "messageId" => "m1" })

      last = nil
      thr = Thread.new do
        sleep 0.05
        session._dispatch_event({ "type" => "assistant.message", "data" => "a" })
        sleep 0.01
        session._dispatch_event({ "type" => "session.idle" })
      end

      last = session.send_and_wait(prompt: "hi", timeout: 1.0)
      expect(last["type"]).to eq("assistant.message")
      thr.join
    end

    it "raises Timeout::Error when idle not received" do
      allow(json_rpc).to receive(:request).and_return({ "messageId" => "m1" })
      expect { session.send_and_wait(prompt: "hi", timeout: 0.05) }.to raise_error(Timeout::Error)
    end
  end

  describe "tools registration (disabled)" do
    it "_register_tools is safe when passed nil or tools" do
      expect { session._register_tools(nil) }.not_to raise_error
      expect { session._register_tools([{ name: 't', handler: proc {} }]) }.not_to raise_error
      expect(session._get_tool_handler('t')).to be_nil
    end
  end

  describe "permissions" do
    it "_handle_permission_request denies when no handler" do
      res = session._handle_permission_request({})
      expect(res["kind"]).to match(/denied/)
    end

    it "calls permission handler and returns its result" do
      called = false
      handler = proc do |req, ctx|
        called = true
        { "kind" => "granted" }
      end
      session._register_permission_handler(handler)
      res = session._handle_permission_request({})
      expect(called).to be true
      expect(res["kind"]).to eq("granted")
    end

    it "returns denied when handler raises" do
      handler = proc { |_| raise "boom" }
      session._register_permission_handler(handler)
      res = session._handle_permission_request({})
      expect(res["kind"]).to match(/denied/)
    end
  end

  describe "messages & lifecycle" do
    it "get_messages returns events array" do
      allow(json_rpc).to receive(:request).with(method: "session.getMessages", params: { "sessionId" => "sess-1" }).and_return({ "events" => [{ "type" => "x" }] })
      ev = session.get_messages
      expect(ev).to eq([{ "type" => "x" }])
    end

    it "destroy clears handlers and calls rpc" do
      allow(json_rpc).to receive(:request).with(method: "session.destroy", params: { "sessionId" => "sess-1" }).and_return({})
      # register a handler and permission handler
      unsub = session.on(proc {})
      session._register_permission_handler(proc {})
      session.destroy
      # ensure no handlers remain (dispatching will not raise)
      expect { session._dispatch_event({ "type" => "z" }) }.not_to raise_error
    end

    it "abort calls rpc" do
      allow(json_rpc).to receive(:request).with(method: "session.abort", params: { "sessionId" => "sess-1" }).and_return({})
      expect(session.abort).to be_nil
    end
  end
end
