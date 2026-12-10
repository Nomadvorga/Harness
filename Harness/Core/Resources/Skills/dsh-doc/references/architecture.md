# Architecture and connection checks

The native app uses SwiftUI, a local HarnessCore Swift package, URLSession and Keychain. Provider protocols include OpenAI Chat Completions, OpenAI Responses, Anthropic Messages and Ollama. A compatible server must implement the chosen protocol and structured tool calls.

The agent loop sends current history plus available tool definitions. It records an assistant message with all requested calls, executes allowed tools, appends one tool result for each call ID, then requests the next turn. Invalid calls become error results. Interrupted runs add matching failure results so future turns remain protocol-valid. Stop cancels local waiting; completed writes cannot be undone automatically.

Available tools depend on Settings: native workspace and bundled skills are always present; web fetch and read-only subagents are optional; GitHub requires a connected PAT; command execution requires a separately connected runtime. A skill document is guidance, not executable code or a permission boundary.

Troubleshooting order:
1. Inspect the Tools panel and provider protocol/model/streaming settings.
2. Read the actual tool error, truncation indicator, exit code and HTTP request details.
3. For runtime, check runtime_info and distinguish host files from device files.
4. For GitHub, verify repository access and current ref without printing credentials. After an ambiguous network failure read the branch before retrying a write.
5. Report checks that require an actual host, account or iOS build; do not claim them based on a source change.

Code map in this repository: Harness/Core/AgentRunner.swift controls the loop; ProviderClient.swift handles protocols; WorkspaceService.swift anchors local paths; ExtendedTools.swift and BuiltInSkills.swift serve instruction documents; RuntimeClient.swift and runtime/server.py implement the optional executor; GitHubClient.swift and GitHubToolExecutor.swift implement PAT-authenticated repository operations. AppStore.swift composes enabled tools and UI state.
