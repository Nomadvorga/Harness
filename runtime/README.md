# Optional remote execution runtime

This Python standard library service gives the native Harness iOS app real Bash, Python and Node execution on a separately administered **POSIX host**. It does not execute shell commands on iOS. Python 3.10+ is required; Bash and Node are optional host installations. There are no pip dependencies.

**This is a trusted-code executor, not a sandbox.** A command has the runtime account's filesystem, network and process permissions. The workspace path checks protect the file API and starting directory from accidental traversal; executed code can access anything the account can access. Use a dedicated unprivileged account or a container with only the workspace mounted, no production credentials, and resource/network limits appropriate to the deployment. Container setup and TLS termination belong to the operator.

## Start on the host

From the repository root, create an existing workspace and generate a strong, random bearer token. The server refuses missing tokens, tokens shorter than 32 bytes, and tokens containing spaces or non-ASCII characters. The token stays in the environment, outside process arguments, and the service removes `HARNESS_RUNTIME_TOKEN` from child environments.

```sh
mkdir -p "$HOME/harness-workspace"
export HARNESS_RUNTIME_TOKEN="$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')"
python3 runtime/server.py --root "$HOME/harness-workspace"
```

The default address is `127.0.0.1:8765`. Keep that default behind a TLS reverse proxy or an authenticated private tunnel. The built-in HTTP server provides no TLS. For a direct private interface, `--bind` and `--port` are explicit operator choices; never expose this service to an untrusted network over cleartext HTTP. The Swift client requires HTTPS except for loopback development. A phone's `127.0.0.1` is the phone, not the execution host: configure the host's reachable HTTPS URL in Harness.

Configure the app with the endpoint URL and the same bearer token. `RuntimeConfiguration` persists only `endpoint`; the token is supplied separately to `RuntimeClient`, normally from Keychain. A disabled/unconfigured runtime leaves ordinary workspace tools available. Runtime file contents are on the host and do not automatically synchronize with the app workspace. Use explicit push/pull operations when provided by the app.

A health check from the host (do not share token-bearing commands or logs):

```sh
curl --fail --header "Authorization: Bearer $HARNESS_RUNTIME_TOKEN" \
  http://127.0.0.1:8765/v1/info
```

## Protocol

Every endpoint requires exactly one `Authorization: Bearer TOKEN` header. Authentication compares the entire bearer value with `hmac.compare_digest`. Requests and responses use UTF-8 JSON. Redirects are never followed by the Swift client, so the bearer token cannot be forwarded to a redirected origin. Successful tool results are JSON objects; request errors use an HTTP error status and `{"error":"message"}`.

- `GET /v1/info`: tool availability, output/time limits, and explicit `sandboxed:false` / `cancel_supported:false`.
- `POST /v1/execute`: exactly `{"name":"TOOL","arguments":{...}}`, with `Content-Type: application/json` and one `Content-Length` header. Chunked bodies are refused. Maximum body size: 256 KiB.

| Tool | Arguments | Result |
| --- | --- | --- |
| `bash` | `command`, optional `cwd`, `timeout_seconds` | `stdout`, `stderr`, `exit_code`, `timed_out`, `truncated`, `duration_seconds` |
| `python` | `code`, optional `cwd`, `timeout_seconds` | Same execution result |
| `node` | `code`, optional `cwd`, `timeout_seconds` | Same execution result |
| `runtime_info` | None | Same as `GET /v1/info` |
| `runtime_read_file` | `path` | `path`, `content`, `truncated` |
| `runtime_write_file` | `path`, `content` | `path`, `written`, `bytes` |
| `runtime_list_files` | Optional `path` | `path`, `entries:[{name,is_directory}]`, `truncated` |

Example execution request:

```json
{"name":"python","arguments":{"code":"import os; print(os.getcwd())","cwd":".","timeout_seconds":5}}
```

`bash`, `python`, `node` and `runtime_write_file` are mutating tools. Execution can change host files even when the code appears to be a read, so ask/agent permission routing must treat all three execution tools as mutating.

## Limits and behavior

- `cwd` and file paths are relative to the configured root. Absolute paths, empty components, `..`, embedded dot components, backslashes and NUL are refused. `.` or an empty string is accepted only for a directory root. File parent directories must already exist.
- File APIs open each directory relative to an existing directory descriptor with `O_NOFOLLOW`, and open final files with `O_NOFOLLOW`; symlink parents and final files are refused. Only regular files are read/written. Listing omits symlinks. The starting command directory is also checked for symlinks. This does not constrain malicious code or concurrent changes by the trusted host account.
- Execution uses actual host subprocesses, with no shell interpolation around Python/Node sources. Bash runs `bash -c`; Python runs the service's interpreter with `-u -c`; Node runs `node -e`. Standard input is closed. The source limit is 128 KiB.
- Host timeout defaults to 30 seconds and must be 0.1–120 seconds. On timeout, the service sends `SIGKILL` to the entire POSIX process group, including ordinary descendants, and reports `timed_out:true`. Code can deliberately escape a process group; account/container boundaries remain the security boundary. Commands returning a nonzero status still produce a successful HTTP tool result with their actual `exit_code`.
- Combined captured stdout/stderr is at most 32,000 Unicode characters. Pipes are drained in fixed-size chunks even after capture fills, so a noisy process cannot grow response memory or deadlock a full pipe. The retained output is a prefix of the interleaved capture; neither stream is promised a separate quota. Check `truncated`.
- File reads retain at most 32,000 characters using a bounded byte read. File writes accept at most 32,000 characters. Invalid UTF-8 is refused. There is no file pagination; callers must reject a truncated pull rather than replacing a local file with incomplete content.
- Listings return at most 500 immediate entries and retain at most 16,000 filename characters. Scanning stops at the limit; ordering applies only to the retained entries. `truncated` means additional entries may exist.
- The Swift client buffers at most 256 KiB of response bytes, refuses oversized `Content-Length` early, and sets request and resource timeouts to 135 seconds, leaving transport overhead after the 120-second maximum host execution. HTTP and decoding errors are surfaced; error bodies are not echoed with credentials. There are no automatic retries of mutating requests.
- The server admits at most eight concurrent HTTP handlers. Excess connections receive 503. Header/body reads have a 10-second socket timeout. Operational request logging is disabled to avoid leaking bearer credentials or source code.

**Cancellation:** there is no cancel endpoint. Cancelling the app task stops the local HTTP request and waiting only. A request already accepted by the host can keep running and modifying files until its host timeout. An HTTP timeout or disconnect also does not prove the operation failed or rolled back. Inspect the host workspace before retrying a command with side effects.

## Tests

From the repository root:

```sh
python3 -m unittest discover -s runtime/tests -v
```

The suite covers real HTTP authentication, constant-time comparison use, JSON/body validation, real workspace read/write/list operations, traversal and symlink refusal, bounded file contents/listings, real process output/exit status, and timeout termination of a process group including descendants. Host execution tests explicitly skip on iOS, whose embedded Python subprocess implementation cannot run Bash/Node or real process groups. Run the complete suite on Linux/macOS CI or the deployment host. Native client tests live in the HarnessCore test target and require a Swift-capable host.
