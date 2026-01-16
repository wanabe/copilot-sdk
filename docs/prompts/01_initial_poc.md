# Role: Ruby Expert
# Task: Create a Minimal PoC for GitHub Copilot Agent SDK in Ruby

I am building a Ruby SDK for the GitHub Copilot Agent.
Please write a minimal proof-of-concept (PoC) script to initialize the connection with the `copilot-agent` binary via JSON-RPC 2.0.

## Requirements:
1. **Standard Library Only**: Use `open3` and `json`. Do not use any external gems.
2. **Process Management**:
   - Start the `copilot-agent` process using `Open3.popen3`.
   - Provide a way to specify the path to the `copilot-agent` binary (e.g., a constant or environment variable).
3. **JSON-RPC Handshake**:
   - Send an `initialize` request to the process's stdin in JSON-RPC 2.0 format.
   - Use a simple newline-delimited JSON format (one JSON object per line).
   - Parameters: `{ "client_name": "ruby-sdk-poc", "client_version": "0.1.0", "capabilities": {} }`
   - ID: 1
4. **Response Handling**:
   - Read the first response from stdout.
   - Parse and print the JSON response to the console.
   - Capture and print any output from stderr for debugging.

## Code Structure:
- Wrap the logic in a class named `CopilotAgentClient`.
- Ensure the code is simple, readable, and includes brief comments for each step.

## Example Output:
The script should effectively start the agent, get the initialization response, and then exit gracefully.
