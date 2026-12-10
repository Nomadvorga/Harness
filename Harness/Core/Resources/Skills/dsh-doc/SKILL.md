# Harness documentation and Pocket compatibility

This is a Harness adaptation of the Fish Pocket skill category, shipped as read-only instructions. It is not an installation of the DSH engine or its plugins. Load references with skill_resource(name="dsh-doc", path="references/architecture.md").

Read the actual tool catalog and relevant project code before explaining a capability. A provider's User-Agent is an HTTP header, not a runtime or CLI installation. Selecting an endpoint does not add tools: Harness supplies tool definitions, receives structured calls, validates arguments, executes them, and sends matching tool results back to the provider.

Use list_files, glob, grep and read_file for the native workspace. Read relevant sections before write_file or edit_file. Use read_file next_offset until the relevant content is complete. Exact edits reject ambiguous matches. Ask mode approves mutations before execution. Agent mode permits them within the user-authorized task.

The six bundled skill categories are dsh-doc, goal-grill, ios-environment, mini-apps, office and office-tools. Workspace skills with the same ID take precedence. list_skills returns source and resource paths; skill reads instruction pages; skill_resource reads shipped references. Instructions never enable missing tools or grant permissions.

GitHub tools appear after connection in Settings. The PAT stays in Keychain and is injected into GitHub HTTP headers by the app. Do not ask the model to repeat or store the token. For direct commits read github_read_ref, inspect intended files, then pass expected_head_sha to github_commit. A commit can target main when the user requests it. No force push. Branch protections and PAT permissions still apply.

Command tools appear after connecting a runtime in Settings. They execute on that host, in a workspace distinct from the device. Call runtime_info first. Use explicit text transfers. If no runtime is connected, report that commands are unavailable and continue with native file tools where possible.

Harness does not contain Cordis plugin loading, DSH configuration APIs, a local shell emulator, built-in Python or Node, Pocket device tools, Office rendering, or the fishapp URL scheme. Do not use Pocket installation paths in Harness commands. For architecture and operational checks read the bundled reference.
