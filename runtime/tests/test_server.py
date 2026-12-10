"""Run with: python3 -m unittest discover -s runtime/tests -v"""
import http.client
import json
import os
from pathlib import Path
import signal
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

from runtime.server import MAX_OUTPUT, Runtime, RuntimeErrorResponse, RuntimeServer

TOKEN = "test-only-" + "a" * 40
HOST_EXECUTION = os.name == "posix" and sys.platform != "ios"


class WorkspaceTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.runtime = Runtime(self.root)

    def tearDown(self):
        self.temporary.cleanup()

    def test_real_file_round_trip_and_listing(self):
        (self.root / "folder").mkdir()
        content = "Hello, 世界 👋\n"
        result = self.runtime.execute("runtime_write_file", {"path": "folder/note.txt", "content": content})
        self.assertTrue(result["written"])
        self.assertEqual((self.root / "folder/note.txt").read_text(), content)
        self.assertEqual(result["bytes"], len(content.encode("utf-8")))
        result = self.runtime.execute("runtime_read_file", {"path": "folder/note.txt"})
        self.assertEqual(result["content"], content)
        self.assertFalse(result["truncated"])
        entries = self.runtime.execute("runtime_list_files", {"path": "folder"})["entries"]
        self.assertEqual(entries, [{"name": "note.txt", "is_directory": False}])

    def test_empty_files_and_overwrite_truncates(self):
        path = self.root / "file"
        path.write_text("old longer contents")
        self.runtime.execute("runtime_write_file", {"path": "file", "content": "new"})
        self.assertEqual(path.read_text(), "new")
        self.runtime.execute("runtime_write_file", {"path": "file", "content": ""})
        self.assertEqual(self.runtime.execute("runtime_read_file", {"path": "file"})["content"], "")

    def test_all_file_and_cwd_paths_refuse_traversal(self):
        for path in ("../outside", "/etc/passwd", "a/../../outside", "a//b", "a/./b", "a\\b", "a\0b"):
            with self.subTest(path=path):
                for name, arguments in (("runtime_read_file", {"path": path}),
                                        ("runtime_write_file", {"path": path, "content": "bad"}),
                                        ("runtime_list_files", {"path": path})):
                    with self.assertRaises(RuntimeErrorResponse):
                        self.runtime.execute(name, arguments)
                with self.assertRaises(RuntimeErrorResponse):
                    self.runtime.checked_cwd(path)

    def test_symlink_files_and_parent_directories_refused(self):
        with tempfile.TemporaryDirectory() as outside:
            target = Path(outside) / "secret"
            target.write_text("untouched")
            try:
                (self.root / "link").symlink_to(target)
                (self.root / "linked-dir").symlink_to(outside, target_is_directory=True)
            except (OSError, NotImplementedError):
                self.skipTest("symbolic links are unavailable")
            for path in ("link", "linked-dir/secret"):
                for name, args in (("runtime_read_file", {"path": path}),
                                   ("runtime_write_file", {"path": path, "content": "bad"})):
                    with self.assertRaises(RuntimeErrorResponse):
                        self.runtime.execute(name, args)
            with self.assertRaises((RuntimeErrorResponse, OSError)):
                self.runtime.checked_cwd("linked-dir")
            self.assertEqual(target.read_text(), "untouched")
            self.assertEqual(self.runtime.execute("runtime_list_files", {})["entries"], [])

    def test_bounded_file_read_and_write(self):
        for content in ("x" * (MAX_OUTPUT + 100), "🌍" * (MAX_OUTPUT + 100)):
            (self.root / "large").write_text(content)
            result = self.runtime.execute("runtime_read_file", {"path": "large"})
            self.assertEqual(result["content"], content[:MAX_OUTPUT])
            self.assertTrue(result["truncated"])
        with self.assertRaises(RuntimeErrorResponse):
            self.runtime.execute("runtime_write_file", {"path": "large", "content": "x" * (MAX_OUTPUT + 1)})
        self.assertEqual((self.root / "large").read_text(), content)

    def test_invalid_utf8_and_nonregular_files_refused(self):
        (self.root / "binary").write_bytes(b"\xff")
        with self.assertRaises(RuntimeErrorResponse):
            self.runtime.execute("runtime_read_file", {"path": "binary"})
        (self.root / "directory").mkdir()
        with self.assertRaises(RuntimeErrorResponse):
            self.runtime.execute("runtime_read_file", {"path": "directory"})

    def test_invalid_unicode_write_preserves_existing_file(self):
        (self.root / "file").write_text("preserve me")
        with self.assertRaises(RuntimeErrorResponse):
            self.runtime.execute("runtime_write_file", {"path": "file", "content": "\ud800"})
        self.assertEqual((self.root / "file").read_text(), "preserve me")

    def test_listing_is_bounded(self):
        for index in range(505):
            (self.root / str(index)).touch()
        result = self.runtime.execute("runtime_list_files", {})
        self.assertEqual(len(result["entries"]), 500)
        self.assertTrue(result["truncated"])

    def test_unknown_tool_argument_and_invalid_timeout(self):
        for name, args in (("unknown", {}), ("runtime_info", {"extra": True}),
                           ("python", {"code": "pass", "timeout_seconds": 121}),
                           ("python", {"code": "pass", "timeout_seconds": True}),
                           ("python", {"code": "pass", "timeout_seconds": float("nan")})):
            with self.assertRaises(RuntimeErrorResponse):
                self.runtime.execute(name, args)


class HTTPTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory()
        cls.server = RuntimeServer(("127.0.0.1", 0), Runtime(cls.temporary.name), TOKEN)
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join(timeout=3)
        cls.temporary.cleanup()

    def request(self, method="GET", path="/v1/info", token=TOKEN, body=None, headers=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=3)
        request_headers = {"Content-Type": "application/json"}
        if token is not None:
            request_headers["Authorization"] = "Bearer " + token
        request_headers.update(headers or {})
        connection.request(method, path, body=body, headers=request_headers)
        response = connection.getresponse()
        result = response.status, json.loads(response.read())
        connection.close()
        return result

    def test_info_requires_bearer_and_is_honest(self):
        for token in (None, "wrong", TOKEN + "x"):
            self.assertEqual(self.request(token=token)[0], 401)
        status, body = self.request()
        self.assertEqual(status, 200)
        self.assertFalse(body["sandboxed"])
        self.assertFalse(body["cancel_supported"])
        self.assertEqual(body["max_timeout_seconds"], 120)

    def test_entire_bearer_is_compared_with_constant_time_function(self):
        import runtime.server as module
        original = module.hmac.compare_digest
        with patch.object(module.hmac, "compare_digest", wraps=original) as compare:
            self.assertEqual(self.request(token="wrong")[0], 401)
            compare.assert_called_once_with(b"Bearer wrong", ("Bearer " + TOKEN).encode())

    def test_execute_file_round_trip_over_http(self):
        body = json.dumps({"name": "runtime_write_file", "arguments": {"path": "http.txt", "content": "remote text"}})
        self.assertTrue(self.request("POST", "/v1/execute", body=body)[1]["written"])
        body = json.dumps({"name": "runtime_read_file", "arguments": {"path": "http.txt"}})
        self.assertEqual(self.request("POST", "/v1/execute", body=body)[1]["content"], "remote text")

    def test_bad_json_traversal_unknown_fields_and_body_limit(self):
        bodies = ["{", "[]", '{"name":"python"}',
                  json.dumps({"name": "runtime_read_file", "arguments": {"path": "../bad"}}),
                  json.dumps({"name": "runtime_info", "arguments": {}, "extra": True}),
                  '{"name":"python","arguments":{"code":"pass","timeout_seconds":NaN}}']
        for body in bodies:
            with self.subTest(body=body):
                self.assertEqual(self.request("POST", "/v1/execute", body=body)[0], 400)
        self.assertEqual(self.request("POST", "/v1/execute", body="x" * (256 * 1024 + 1))[0], 413)
        self.assertEqual(self.request("POST", "/v1/execute", body="{}", headers={"Content-Type": "text/plain"})[0], 415)

    def test_authentication_happens_before_body_parsing(self):
        self.assertEqual(self.request("POST", "/v1/execute", token="wrong", body="bad JSON")[0], 401)
        self.assertEqual(self.request(path="/other")[0], 404)

    def test_weak_or_invalid_server_tokens_refused(self):
        for token in ("", "weak", "x" * 513, "x" * 32 + "\n", "é" * 32):
            with self.assertRaises(ValueError):
                RuntimeServer(("127.0.0.1", 0), self.server.runtime, token)


@unittest.skipUnless(HOST_EXECUTION, "requires real POSIX process groups; local iOS subprocess only runs Python")
class HostExecutionTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.runtime = Runtime(self.root)

    def tearDown(self):
        self.temporary.cleanup()

    def test_python_execution_exit_status_stderr_and_cwd(self):
        (self.root / "subdir").mkdir()
        result = self.runtime.execute("python", {"code": "import os,sys; print(os.path.basename(os.getcwd())); print('problem', file=sys.stderr); sys.exit(7)", "cwd": "subdir"})
        self.assertEqual(result["stdout"], "subdir\n")
        self.assertEqual(result["stderr"], "problem\n")
        self.assertEqual(result["exit_code"], 7)
        self.assertFalse(result["timed_out"])

    def test_bash_and_node_execute_when_installed(self):
        for name, source in (("bash", "printf 'shell works'"), ("node", "process.stdout.write('node works')")):
            with self.subTest(name=name):
                if not self.runtime.info()["available"][name]:
                    continue
                result = self.runtime.execute(name, {"command" if name == "bash" else "code": source})
                self.assertEqual(result["exit_code"], 0)
                self.assertIn("works", result["stdout"])

    def test_large_output_is_drained_with_bounded_capture(self):
        result = self.runtime.execute("python", {"code": "import sys; sys.stdout.write('🌍'*200000); sys.stderr.write('e'*200000)", "timeout_seconds": 5})
        self.assertEqual(len(result["stdout"]) + len(result["stderr"]), MAX_OUTPUT)
        self.assertTrue(result["truncated"])
        self.assertEqual(result["exit_code"], 0)
        self.assertFalse(result["timed_out"])

    def test_child_environment_does_not_inherit_runtime_token(self):
        with patch.dict(os.environ, {"HARNESS_RUNTIME_TOKEN": TOKEN}):
            result = self.runtime.execute("python", {"code": "import os; print(os.environ.get('HARNESS_RUNTIME_TOKEN', 'absent'))"})
        self.assertEqual(result["stdout"], "absent\n")

    def test_timeout_kills_process_group_including_children(self):
        pidfile = self.root / "child.pid"
        code = "import subprocess,sys,time; child=subprocess.Popen([sys.executable,'-c','import time; time.sleep(60)']); open('child.pid','w').write(str(child.pid)); print('started', flush=True); time.sleep(60)"
        started = time.monotonic()
        result = self.runtime.execute("python", {"code": code, "timeout_seconds": 0.5})
        self.assertTrue(result["timed_out"])
        self.assertLess(time.monotonic() - started, 3)
        self.assertEqual(result["exit_code"], -signal.SIGKILL)
        pid = int(pidfile.read_text())
        # Zombies have exited but can briefly remain until the host's init reaps them.
        procstat = Path(f"/proc/{pid}/stat")
        if procstat.exists():
            self.assertEqual(procstat.read_text().split(") ", 1)[1][0], "Z")
        else:
            with self.assertRaises(ProcessLookupError):
                os.kill(pid, 0)

    def test_timeout_applies_when_process_closes_output_pipes(self):
        result = self.runtime.execute("python", {"code": "import os,time; os.close(1); os.close(2); time.sleep(60)", "timeout_seconds": 0.2})
        self.assertTrue(result["timed_out"])

    def test_timeout_applies_when_parent_exits_but_descendant_keeps_pipes(self):
        code = "import subprocess,sys; subprocess.Popen([sys.executable,'-c','import time; time.sleep(60)'])"
        result = self.runtime.execute("python", {"code": code, "timeout_seconds": 0.2})
        self.assertTrue(result["timed_out"])


if __name__ == "__main__":
    unittest.main()
