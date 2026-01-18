# frozen_string_literal: true

require "thread"

module Copilot
  class Session
    attr_reader :session_id

    def initialize(session_id, json_rpc_client)
      @session_id = session_id
      @json_rpc_client = json_rpc_client

      @event_handlers = Set.new
      @event_handlers_mutex = Mutex.new

      @tool_handlers = {}
      @tool_handlers_mutex = Mutex.new

      @permission_handler = nil
      @permission_handler_mutex = Mutex.new
    end

    def send(prompt:, attachments: nil, mode: nil)
      raise "Session not connected" unless @json_rpc_client

      payload = {
        "sessionId" => @session_id,
        "prompt" => prompt,
        "attachments" => attachments,
        "mode" => mode
      }

      response = @json_rpc_client.request(method: "session.send", params: payload)
      response && response["messageId"]
    end

    def send_and_wait(prompt:, attachments: nil, mode: nil, timeout: nil)
      effective_timeout = timeout || 60.0

      mutex = Mutex.new
      cond = ConditionVariable.new

      error_event = nil
      last_assistant_message = nil
      idle = false

      handler = proc do |event|
        if event.is_a?(Hash) && event["type"] == "assistant.message"
          last_assistant_message = event
        elsif event.is_a?(Hash) && event["type"] == "session.idle"
          mutex.synchronize do
            idle = true
            cond.signal
          end
        elsif event.is_a?(Hash) && event["type"] == "session.error"
          error_event = StandardError.new("Session error: #{event["data"]}")
          mutex.synchronize do
            idle = true
            cond.signal
          end
        end
      end

      unsubscribe = on(handler)
      begin
        send(prompt: prompt, attachments: attachments, mode: mode)
        mutex.synchronize do
          start_time = Time.now
          until idle
            remaining = effective_timeout - (Time.now - start_time)
            raise Timeout::Error, "Timeout after #{effective_timeout}s waiting for session.idle" if remaining <= 0

            cond.wait(mutex, remaining)
          end
        end

        raise error_event if error_event
        last_assistant_message
      ensure
        unsubscribe.call
      end
    end

    def on(handler)
      @event_handlers_mutex.synchronize { @event_handlers.add(handler) }

      -> {
        @event_handlers_mutex.synchronize { @event_handlers.delete(handler) }
      }
    end

    def _dispatch_event(event)
      handlers = nil
      @event_handlers_mutex.synchronize { handlers = @event_handlers.to_a }

      handlers.each do |h|
        begin
          h.call(event)
        rescue StandardError => e
          warn "Error in session event handler: #{e}"
        end
      end
    end

    def _register_tools(tools)
      @tool_handlers_mutex.synchronize do
        @tool_handlers.clear
        return unless tools

        # Tool registration is intentionally disabled for now.
        # The original implementation would iterate over `tools` and
        # register handlers by tool.name. That logic is commented out
        # until tool-related behavior is implemented.
        #
        # tools.each do |tool|
        #   next unless tool.respond_to?(:name) && tool.respond_to?(:handler)
        #   @tool_handlers[tool.name] = tool.handler
        # end
      end
    end

    def _get_tool_handler(name)
      @tool_handlers_mutex.synchronize { @tool_handlers[name] }
    end

    def _register_permission_handler(handler)
      @permission_handler_mutex.synchronize { @permission_handler = handler }
    end

    def _handle_permission_request(request)
      handler = nil
      @permission_handler_mutex.synchronize { handler = @permission_handler }

      unless handler
        return { "kind" => "denied-no-approval-rule-and-could-not-request-from-user" }
      end

      begin
        result = handler.call(request, { "session_id" => @session_id })
        result
      rescue StandardError
        { "kind" => "denied-no-approval-rule-and-could-not-request-from-user" }
      end
    end

    def get_messages
      raise "Session not connected" unless @json_rpc_client

      response = @json_rpc_client.request(method: "session.getMessages", params: { "sessionId" => @session_id })
      events = response["events"] || []
      events
    end

    def destroy
      raise "Session not connected" unless @json_rpc_client

      @json_rpc_client.request(method: "session.destroy", params: { "sessionId" => @session_id })
      @event_handlers_mutex.synchronize { @event_handlers.clear }
      @tool_handlers_mutex.synchronize { @tool_handlers.clear }
      @permission_handler_mutex.synchronize { @permission_handler = nil }
      nil
    end

    def abort
      raise "Session not connected" unless @json_rpc_client

      @json_rpc_client.request(method: "session.abort", params: { "sessionId" => @session_id })
      nil
    end
  end
end
