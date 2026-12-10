#!/usr/bin/env python3
"""Optional trusted-host runtime. This is an authenticated executor, NOT a sandbox."""
import argparse
import codecs
import hmac
import json
import math
import os
from pathlib import Path
import selectors
import shutil
import signal
import stat
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MAX_OUTPUT = 32_000
MAX_BODY = 256 * 1024
MAX_TIMEOUT = 120.0
DEFAULT_TIMEOUT = 30.0
TOOLS = {"bash", "python", "node", "runtime_read_file", "runtime_write_file", "runtime_list_files"}


class RuntimeErrorResponse(Exception):
    def __init__(self, message, status=400):
        super().__init__(message)
        self.status = status


def require_string(arguments, key):
    value = arguments.get(key)
    if not isinstance(value, str) or "\0" in value:
        raise RuntimeErrorResponse(f"{key} must be a string without NUL characters")
    return value


class Runtime:
    def __init__(self, root):
        self.root = Path(root).resolve(strict=True)
        if not self.root.is_dir():
            raise ValueError("workspace root must be an existing directory")

    def info(self):
        return {"runtime": "Harness trusted-host runtime", "version": 1,
                "tools": sorted(TOOLS | {"runtime_info"}),
                "available": {"bash": shutil.which("bash") is not None,
                              "python": True, "node": shutil.which("node") is not None},
                "max_output_chars": MAX_OUTPUT, "max_timeout_seconds": MAX_TIMEOUT,
                "cancel_supported": False, "sandboxed": False,
                "security": "Trusted code only; run in a dedicated account or container. Commands have the account's filesystem and network access."}

    @staticmethod
    def components(path, allow_root=False):
        if not isinstance(path, str) or len(path) > 4096 or "\0" in path or "\\" in path:
            raise RuntimeErrorResponse("invalid relative path")
        if allow_root and path in ("", "."):
            return []
        components = path.split("/")
        if not path or path.startswith("/") or any(p in ("", ".", "..") for p in components):
            raise RuntimeErrorResponse("path must be relative without dot or parent components")
        return components

    def directory_fd(self, components):
        """Open every parent relative to an already-open directory, refusing symlinks."""
        fd = os.open(self.root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            for component in components:
                next_fd = os.open(component, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
                os.close(fd)
                fd = next_fd
            return fd
        except BaseException:
            os.close(fd)
            raise

    def checked_cwd(self, value):
        components = self.components(value, allow_root=True)
        fd = self.directory_fd(components)
        os.close(fd)
        return self.root.joinpath(*components)

    def execute(self, name, arguments):
        if not isinstance(name, str) or name not in TOOLS | {"runtime_info"} or not isinstance(arguments, dict):
            raise RuntimeErrorResponse("unknown tool or invalid arguments")
        allowed = {"runtime_info": set(), "bash": {"command", "cwd", "timeout_seconds"},
                   "python": {"code", "cwd", "timeout_seconds"}, "node": {"code", "cwd", "timeout_seconds"},
                   "runtime_read_file": {"path"}, "runtime_write_file": {"path", "content"},
                   "runtime_list_files": {"path"}}[name]
        if set(arguments) - allowed:
            raise RuntimeErrorResponse("unknown argument fields")
        try:
            if name == "runtime_info":
                return self.info()
            if name in {"bash", "python", "node"}:
                return self.run(name, arguments)
            if name == "runtime_list_files":
                return self.list_files(arguments.get("path", "."))
            components = self.components(require_string(arguments, "path"))
            parent = self.directory_fd(components[:-1])
            try:
                flags = os.O_NOFOLLOW | os.O_NONBLOCK
                if name == "runtime_write_file":
                    content = require_string(arguments, "content")
                    if len(content) > MAX_OUTPUT:
                        raise RuntimeErrorResponse("content exceeds 32000 characters")
                    encoded = content.encode("utf-8")
                    # Do not truncate until the opened target is confirmed to be a regular file.
                    fd = os.open(components[-1], flags | os.O_WRONLY | os.O_CREAT, 0o600, dir_fd=parent)
                else:
                    fd = os.open(components[-1], flags | os.O_RDONLY, dir_fd=parent)
                with os.fdopen(fd, "wb" if name == "runtime_write_file" else "rb") as handle:
                    if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
                        raise RuntimeErrorResponse("only regular files are supported")
                    if name == "runtime_write_file":
                        handle.truncate(0)
                        handle.write(encoded)
                        return {"path": arguments["path"], "written": True, "bytes": len(encoded)}
                    # UTF-8 has at most four bytes per character; memory never scales with file size.
                    raw = handle.read(MAX_OUTPUT * 4 + 1)
                    decoder = codecs.getincrementaldecoder("utf-8")("strict")
                    text = decoder.decode(raw, final=len(raw) < MAX_OUTPUT * 4 + 1)
                    content = text[:MAX_OUTPUT]
                    return {"path": arguments["path"], "content": content,
                            "truncated": len(text) > MAX_OUTPUT or len(raw) == MAX_OUTPUT * 4 + 1}
            finally:
                os.close(parent)
        except (OSError, UnicodeError) as error:
            # Avoid leaking absolute host paths in API errors.
            raise RuntimeErrorResponse(f"workspace operation failed: {type(error).__name__}") from error

    def list_files(self, path):
        fd = self.directory_fd(self.components(path, allow_root=True))
        entries = []
        chars = 0
        truncated = False
        try:
            with os.scandir(fd) as iterator:
                for entry in iterator:
                    if entry.is_symlink():
                        continue
                    if len(entries) >= 500 or chars + len(entry.name) > 16_000:
                        truncated = True
                        break
                    chars += len(entry.name)
                    entries.append({"name": entry.name, "is_directory": entry.is_dir(follow_symlinks=False)})
        finally:
            os.close(fd)
        return {"path": path, "entries": sorted(entries, key=lambda entry: entry["name"]), "truncated": truncated}

    def run(self, name, arguments):
        source = require_string(arguments, "command" if name == "bash" else "code")
        if len(source.encode("utf-8")) > 128 * 1024:
            raise RuntimeErrorResponse("source exceeds 128 KiB")
        timeout = arguments.get("timeout_seconds", DEFAULT_TIMEOUT)
        if isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or not math.isfinite(timeout) or not 0.1 <= timeout <= MAX_TIMEOUT:
            raise RuntimeErrorResponse("timeout_seconds must be between 0.1 and 120")
        cwd = self.checked_cwd(arguments.get("cwd", "."))
        executable = sys.executable if name == "python" else shutil.which(name)
        if not executable:
            raise RuntimeErrorResponse(f"{name} is not installed on the host", 503)
        argv = [executable, "-c" if name in {"bash", "python"} else "-e", source]
        if name == "python":
            argv.insert(1, "-u")
        started = time.monotonic()
        environment = os.environ.copy()
        environment.pop("HARNESS_RUNTIME_TOKEN", None)
        process = subprocess.Popen(argv, cwd=cwd, env=environment, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE, start_new_session=True)
        output = {"stdout": [], "stderr": []}
        decoders = {key: codecs.getincrementaldecoder("utf-8")("replace") for key in output}
        remaining = MAX_OUTPUT
        truncated = False
        timed_out = False

        def capture(key, raw, final=False):
            nonlocal remaining, truncated
            text = decoders[key].decode(raw, final=final)
            if len(text) > remaining:
                truncated = True
            kept = text[:remaining]
            if kept:
                output[key].append(kept)
                remaining -= len(kept)

        def kill_group():
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

        try:
            with selectors.DefaultSelector() as selector:
                for key, pipe in (("stdout", process.stdout), ("stderr", process.stderr)):
                    os.set_blocking(pipe.fileno(), False)
                    selector.register(pipe, selectors.EVENT_READ, key)
                deadline = started + timeout
                while selector.get_map() or process.poll() is None:
                    now = time.monotonic()
                    if now >= deadline:
                        timed_out = True
                        kill_group()
                        break
                    for selected, _ in selector.select(min(0.1, deadline - now)):
                        raw = os.read(selected.fileobj.fileno(), 8192)
                        capture(selected.data, raw, final=not raw)
                        if not raw:
                            selector.unregister(selected.fileobj)
                    # Keep checking deadlines even if children close both pipes and keep running.
                    if not selector.get_map() and process.poll() is None:
                        try:
                            process.wait(timeout=min(0.05, max(0.001, deadline - time.monotonic())))
                        except subprocess.TimeoutExpired:
                            pass
            # After killing the entire group, collect only immediately available bytes, bounded.
            if timed_out:
                for key, pipe in (("stdout", process.stdout), ("stderr", process.stderr)):
                    try:
                        capture(key, os.read(pipe.fileno(), 8192))
                    except BlockingIOError:
                        pass
            process.wait(timeout=1)
        finally:
            if process.poll() is None:
                kill_group()
                process.wait(timeout=1)
            process.stdout.close()
            process.stderr.close()
        return {"stdout": "".join(output["stdout"]), "stderr": "".join(output["stderr"]),
                "exit_code": process.returncode, "timed_out": timed_out, "truncated": truncated,
                "duration_seconds": round(time.monotonic() - started, 3)}


class RuntimeServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, address, runtime, token):
        if not isinstance(token, str) or not 32 <= len(token.encode("utf-8")) <= 512 or any(ord(c) < 33 or ord(c) > 126 for c in token):
            raise ValueError("HARNESS_RUNTIME_TOKEN must be 32–512 printable ASCII characters without spaces; generate it with secrets.token_urlsafe(32)")
        self.runtime = runtime
        self.token = token.encode("ascii")
        self.slots = threading.BoundedSemaphore(8)
        super().__init__(address, Handler)

    def process_request(self, request, client_address):
        if not self.slots.acquire(blocking=False):
            try:
                request.settimeout(1)
                request.sendall(b"HTTP/1.0 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            finally:
                self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self.slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.slots.release()


class Handler(BaseHTTPRequestHandler):
    server_version = "HarnessRuntime/1"

    def setup(self):
        super().setup()
        self.connection.settimeout(10)

    def log_message(self, format, *args):
        # No paths, request bodies or bearer tokens in logs.
        pass

    def respond(self, status, result):
        encoded = json.dumps(result, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(encoded)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(encoded)
        self.close_connection = True

    def authenticated(self):
        values = self.headers.get_all("Authorization", [])
        value = values[0].encode("utf-8") if len(values) == 1 else b""
        # Compare the entire bearer value in constant time, including the scheme.
        return hmac.compare_digest(value, b"Bearer " + self.server.token)

    def dispatch(self, post=False):
        try:
            if not self.authenticated():
                self.respond(401, {"error": "unauthorized"})
                return
            if not post and self.path == "/v1/info":
                self.respond(200, self.server.runtime.info())
                return
            if not post or self.path != "/v1/execute":
                raise RuntimeErrorResponse("not found", 404)
            if self.headers.get("Transfer-Encoding") is not None:
                raise RuntimeErrorResponse("transfer encoding is unsupported")
            lengths = self.headers.get_all("Content-Length", [])
            if len(lengths) != 1 or not lengths[0].isdigit():
                raise RuntimeErrorResponse("one Content-Length is required", 411)
            length = int(lengths[0])
            if not 0 < length <= MAX_BODY:
                raise RuntimeErrorResponse("request body exceeds limit", 413)
            if self.headers.get_content_type() != "application/json":
                raise RuntimeErrorResponse("application/json required", 415)
            raw = self.rfile.read(length)
            if len(raw) != length:
                raise RuntimeErrorResponse("incomplete request body")
            try:
                body = json.loads(raw, parse_constant=lambda value: (_ for _ in ()).throw(ValueError(value)))
            except (ValueError, UnicodeError, RecursionError) as error:
                raise RuntimeErrorResponse("invalid JSON") from error
            if not isinstance(body, dict) or set(body) != {"name", "arguments"}:
                raise RuntimeErrorResponse("body requires name and arguments only")
            self.respond(200, self.server.runtime.execute(body["name"], body["arguments"]))
        except RuntimeErrorResponse as error:
            self.respond(error.status, {"error": str(error)})
        except (BrokenPipeError, ConnectionResetError, TimeoutError):
            # Disconnect does not claim to cancel accepted execution.
            self.close_connection = True
        except Exception:
            self.respond(500, {"error": "runtime failure"})

    def do_GET(self):
        self.dispatch()

    def do_POST(self):
        self.dispatch(post=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", required=True, help="existing host workspace directory")
    parser.add_argument("--bind", default="127.0.0.1", help="loopback by default; use a TLS reverse proxy for remote access")
    parser.add_argument("--port", type=int, default=8765)
    args = parser.parse_args()
    if os.name != "posix" or sys.platform == "ios":
        parser.error("runtime execution requires a real POSIX host; iOS is not supported")
    try:
        server = RuntimeServer((args.bind, args.port), Runtime(args.root), os.environ.get("HARNESS_RUNTIME_TOKEN", ""))
    except (ValueError, OSError) as error:
        parser.error(str(error))
    print(f"Harness runtime listening on {args.bind}:{server.server_port}; trusted code only, not a sandbox", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
