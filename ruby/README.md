# Ruby PoC for GitHub Copilot Agent SDK ✅

This folder contains a minimal proof-of-concept script to initialize a connection with the `copilot` binary via JSON-RPC 2.0 using only Ruby standard library.

Files
- `copilot_agent_poc.rb` — Minimal PoC. Starts the agent, sends an `initialize` request, reads and prints the first JSON response, prints stderr output for debugging, and exits gracefully.

Usage
1. Ensure a `copilot` binary named `copilot` is available in your PATH.

```bash
# Run the PoC with default settings
ruby ruby/copilot_agent_poc.rb
```

To change the binary path or timeout for this PoC, edit the `DEFAULT_AGENT` and `DEFAULT_TIMEOUT` constants near the top of `ruby/copilot_agent_poc.rb`.

Notes
- Uses `open3` and `json` only (no external gems).
- `ruby/copilot_agent_poc.rb` is now a compact, single-file procedural PoC. It uses strict LSP (Content-Length) framing, no env vars, and hardcoded defaults (`copilot`, 5s timeout). To change defaults, edit the constants at the top of the file.
- Intended as a minimal but correct PoC; production code should add robust error handling and a message loop if necessary.
