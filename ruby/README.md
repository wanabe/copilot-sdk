# Ruby PoC for GitHub Copilot Agent SDK ✅

This folder contains a minimal proof-of-concept script to initialize a connection with the `copilot-agent` binary via JSON-RPC 2.0 using only Ruby standard library.

Files
- `copilot_agent_poc.rb` — Minimal PoC. Starts the agent, sends an `initialize` request, reads and prints the first JSON response, prints stderr output for debugging, and exits gracefully.

Usage
1. Ensure `copilot-agent` binary is available in your PATH or set `COPILOT_AGENT_PATH` to the binary path.

```bash
# Run with default agent command (must be in PATH)
ruby ruby/copilot_agent_poc.rb

# Or specify the path explicitly
COPILOT_AGENT_PATH=/path/to/copilot-agent ruby ruby/copilot_agent_poc.rb
```

Notes
- Uses `open3` and `json` only (no external gems).
- Sends a single JSON-RPC `initialize` request (ID 1) and expects newline-delimited JSON in responses.
- Intended as a minimal starting point; production code should add robust error handling and message framing if necessary.
