# Copilot Ruby SDK

Ruby SDK for programmatic control of GitHub Copilot CLI via JSON-RPC.

**Note:** This SDK is in technical preview and may change in breaking ways.

Developer note: The examples and API usage shown in this README describe the
intended developer experience (the UX we are aiming for). The current
implementation is a technical preview and may not yet match these examples or
usage patterns exactly. If you find differences between the README and the
library behavior, consult the implementation and the specs under `ruby/spec`
for the source of truth. Feedback and contributions are welcome.

## Installation

At the SDK stage you can expect a gem installation:

```bash
# Example:
gem install copilot-sdk
# Or add to Gemfile:
# gem "copilot-sdk"
```

## Quick Start

This example shows the intended *developer experience* with a simple synchronous API and event callbacks.

```ruby
require "copilot"

Copilot::Client.new do |client|
  client.create_session(model: "gpt-5") do |session|
    session.on_event do |event|
      case event.type
      when "assistant.message"
        puts event.data.content
      when "session.idle"
        session.idle
      end
    end

    session.send(prompt: "What is 2+2?")
    session.run # Wait until idle
  end
end
```

## Features (goal)

- ☐ Full JSON-RPC protocol support
- ☐ stdio and TCP transports
- ☐ Real-time streaming events
- ☐ Session history with `get_messages()`
- ☐ Type hints throughout

## API Reference

### Copilot::Client

```ruby
client = Copilot::Client.new(
  cli_path: "copilot",     # path to CLI executable
  cli_url: nil,            # optional URL to connect to existing server
  use_stdio: true,         # default true
  log_level: :info,        # :debug, :info, :warn, :error
  auto_start: true,
  auto_restart: true,
)
client.start

session = client.create_session(model: "gpt-5")
session.on_event { |e| puts e }
session.send(prompt: "Hello")
```

or

```ruby
class MySession < Copilot::Session
  def on_event(event)
    puts event
  end
end

Copilot::Client.new(
  cli_path: "copilot",     # path to CLI executable
  cli_url: nil,            # optional URL to connect to existing server
  use_stdio: true,         # default true
  log_level: :info,        # :debug, :info, :warn, :error
  auto_start: true,
  auto_restart: true,
) do |client|
  MySession.new(client: client, model: "gpt-5") do |session|
    session.send(prompt: "Hello")
  end
end
```

**Copilot::Client Options:**
- `cli_path` (String) — path to `copilot` executable
- `cli_url` (String, optional) — connect to remote CLI server instead of spawning
- `cwd` (String) — working directory for spawned process
- `use_stdio` (Boolean) — use stdio (default) vs TCP
- `log_level` (Symbol)
- `auto_start`, `auto_restart` (Boolean)

### Tools

Define tools with a small DSL; the SDK will generate JSON schemas and handle calls:

```ruby
client.define_tool(:lookup_issue, description: "Fetch issue") do |params|
  # params is a Ruby hash validated against generated schema
  fetch_issue(params[:id]).summary
end

session = client.create_session(model: "gpt-5", tools: [:lookup_issue])
```

or

```ruby
class MyTool < Copilot::Tool
  # Fetch issue
  def lookup_issue(id:)
    # params is given as keyword arguments
    fetch_issue(id).summary
  end
end

session = client.create_session(model: "gpt-5", tools: [MyTool.new])
```

## Streaming

```ruby
require "copilot"

Copilot::Client.start do |client|
  client.create_session(model: "gpt-5", streaming: true) do |session|
    session.on_event do |event|
      case event.type
      when "assistant.message_delta", "assistant.reasoning_delta"
        print event.data.delta_content
        $stdout.flush
      when "assistant.message"
        puts "", "--- Final message ---", event.data.content
      when "assistant.reasoning"
        puts "--- Reasoning ---", event.data.content
      when "session.idle"
        session.idle
      end
    end

    session.send(prompt: "Tell me a short story")
    session.run
  end
end
```

Streaming support should deliver incremental events (deltas) and final complete events:

- `assistant.message_delta` — partial text chunks
- `assistant.message` — final complete message

The SDK will provide utility helpers to accumulate deltas or yield them to a block for streaming consumption.

## Requirements

- Ruby >= 3.0 (recommended)
- GitHub Copilot CLI installed and accessible
