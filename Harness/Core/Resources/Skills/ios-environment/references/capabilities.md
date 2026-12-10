# Capability matrix

| Capability | Native Harness | Connected runtime |
| --- | --- | --- |
| UTF-8 files | read/write/edit/list/search, sandboxed device workspace | explicit runtime file tools, host workspace |
| Python / Node / Bash | not embedded | actual host subprocesses when installed |
| git commands | no local CLI | available only if installed on host |
| GitHub via PAT | typed app tools, Keychain token | no app PAT forwarded |
| Office rendering | no built-in tools | requires host dependencies |
| Mini-app gallery | no Pocket gallery | portable files / host preview |
| iOS native build | cannot compile on phone | requires macOS and Xcode |

Runtime setup: start runtime/server.py on the host with HARNESS_RUNTIME_TOKEN (at least 32 bytes) and --root pointing to an existing workspace directory. It binds loopback by default. Put an HTTPS reverse proxy or authenticated private tunnel in front for access from an iPhone; the client accepts plain HTTP only on loopback. Enter URL and separate runtime token in Settings → Command runtime. localhost on the iPhone is the iPhone, not the host computer. Server details and exact flags are documented in runtime/README.md.

The runtime reports executable availability. It does not install software automatically. The supplied service has a fixed workspace root, finite command deadlines and bounded text output. Commands run with the account's ambient host permissions. Never put unrelated credentials in that account or workspace. Use a separate token from GitHub/provider keys.

A remote runtime is optional. Without it, native editing, provider chats, skill loading and connected GitHub API tools remain usable. Do not claim a dependency is available solely because an instruction document mentions it.
