import http.server
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "app"))
import stack


class TestStackCLI(unittest.TestCase):
    def test_macos_arm64_uses_mlx_and_127(self):
        cfg = stack.default_config()
        backend, specs = stack.plan_processes("Darwin", "arm64", cfg, python_exe="/py")
        self.assertEqual(backend, "mlx")
        self.assertEqual([s.port for s in specs], [8080, 8081, 8082])
        self.assertIn("127.0.0.1", specs[0].cmd)
        self.assertIn("--max-kv-size", specs[0].cmd)
        self.assertIn("--embedding-model", specs[2].cmd)

    def test_linux_uses_llama_cpp_with_np1_and_ngl(self):
        cfg = stack.default_config()
        cfg["allow_lan"] = True
        cfg["ngl"] = 42
        backend, specs = stack.plan_processes("Linux", "x86_64", cfg)
        self.assertEqual(backend, "llama_cpp")
        self.assertEqual(specs[0].cmd[0], "llama-server")
        self.assertIn("0.0.0.0", specs[0].cmd)
        self.assertIn("-np", specs[0].cmd)
        self.assertIn("42", specs[0].cmd)
        self.assertIn("--embeddings", specs[2].cmd)

    def test_prompt_cache_is_saved_before_the_think_block(self):
        cfg = stack.default_config()
        _, specs = stack.plan_processes("Darwin", "arm64", cfg, python_exe="/py")
        self.assertEqual(specs[0].env["APC_CHECKPOINT_GUARD_TOKENS"], "4")
        self.assertEqual(specs[0].env["APC_DISK_MAX_GB"], "5")
        self.assertEqual(specs[0].env["APC_CHECKPOINT_INTERVAL_TOKENS"], "4096")
        cfg["apc"] = False
        _, specs = stack.plan_processes("Darwin", "arm64", cfg, python_exe="/py")
        self.assertFalse(specs[0].env)

    def test_longest_answer(self):
        def flag(**changes):
            cfg = {**stack.default_config(), **changes}
            cmd = stack.plan_processes("Darwin", "arm64", cfg, python_exe="/py")[1][0].cmd
            return cmd[cmd.index("--max-tokens") + 1] if "--max-tokens" in cmd else None

        with mock.patch.dict(os.environ):
            os.environ.pop("MLX_VLM_MAX_TOKENS", None)
            self.assertEqual(flag(), "6144")
            self.assertEqual(flag(ctx=999999), "8192")
            self.assertIsNone(flag(ctx=8191))
            self.assertEqual(flag(max_tokens="4096"), "4096")
            self.assertEqual(flag(max_tokens=8192, ctx=8192), "4096")
            for bad in ("long", "", 0, -5, None):
                with self.assertRaisesRegex(ValueError, "max_tokens"):
                    flag(max_tokens=bad)
            os.environ["MLX_VLM_MAX_TOKENS"] = "3000"
            self.assertIsNone(flag())
            self.assertEqual(flag(max_tokens="4096"), "4096")

    def test_empty_kv_bits_and_reranker_router(self):
        cfg = stack.default_config()
        cfg["kv_bits"] = ""
        cfg["router"]["model"] = "/m/reranker-qwen3-4b"
        _, specs = stack.plan_processes("Darwin", "arm64", cfg, python_exe="/py")
        self.assertNotIn("--kv-bits", specs[0].cmd)
        self.assertIn("--reranker-model", specs[1].cmd)
        self.assertNotIn("--model", specs[1].cmd)
        _, specs = stack.plan_processes("Darwin", "arm64", stack.default_config(), python_exe="/py")
        self.assertIn("--kv-bits", specs[0].cmd)
        self.assertIn("--model", specs[1].cmd)

    def test_extra_models_get_their_own_process(self):
        cfg = stack.default_config()
        cfg["extra"] = [{"label": "Reranker", "model": "/m/r", "port": 8083}]
        for os_name, arch in (("Darwin", "arm64"), ("Linux", "x86_64")):
            _, specs = stack.plan_processes(os_name, arch, cfg, python_exe="/py")
            self.assertEqual((specs[-1].name, specs[-1].port), ("extra-8083", 8083))
            self.assertIn("/m/r", specs[-1].cmd)

    def test_external_spawns_nothing(self):
        cfg = stack.default_config()
        cfg["backend"] = "external"
        backend, specs = stack.plan_processes("Linux", "x86_64", cfg)
        self.assertEqual(backend, "external")
        self.assertEqual(specs, [])

    def test_invalid_config_version_raises(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "stack.json"
            p.write_text(json.dumps({"version": 99}))
            with self.assertRaises(ValueError):
                stack.load_config(p)

    def test_health_200_and_503(self):
        class Handler(http.server.BaseHTTPRequestHandler):
            code = 503

            def do_GET(self):
                self.send_response(Handler.code)
                self.end_headers()

            def log_message(self, format, *args):
                pass

        srv = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        port = srv.server_address[1]
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            self.assertEqual(stack.check_health(port, timeout=1.0), "loading")
            Handler.code = 200
            self.assertEqual(stack.check_health(port, timeout=1.0), "ready")
        finally:
            srv.shutdown()
            srv.server_close()

    def test_unreadable_opencode_config_is_not_overwritten(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "opencode.json"
            for text in ('{"mcp": {},}', "// note\n{}", "[]"):
                path.write_text(text)
                with self.assertRaises(ValueError):
                    stack.write_opencode_config(stack.default_config(), path)
                self.assertEqual(path.read_text(), text)

    def test_stop_spares_a_process_that_reused_the_pid(self):
        with tempfile.TemporaryDirectory() as d:
            proc = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])
            self.addCleanup(proc.wait)
            self.addCleanup(proc.kill)
            pid_path = Path(d) / "server.pid"
            pid_path.write_text(f"{proc.pid}\n")
            os.utime(pid_path, (time.time() - 3600, time.time() - 3600))  # file older than the process
            self.assertIn("stale", stack.stop_name("server", Path(d)))
            self.assertIsNone(proc.poll())
            self.assertFalse(pid_path.exists())
            pid_path.write_text(f"{proc.pid}\n")
            stack.stop_name("server", Path(d))
            self.assertIsNotNone(proc.wait(timeout=5))

    def test_second_start_leaves_a_loading_server_alone(self):
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        spec = stack.ProcessSpec("server", port, [sys.executable, "-c", "import time; time.sleep(30)"])
        with tempfile.TemporaryDirectory() as d:
            pid_path = Path(d) / "server.pid"
            self.assertIn("started", stack.start_spec(spec, Path(d)))
            first = pid_path.read_text()
            self.addCleanup(stack.stop_name, "server", Path(d))
            self.assertIn("already starting", stack.start_spec(spec, Path(d)))
            self.assertEqual(pid_path.read_text(), first)
            stack.stop_name("server", Path(d))
            pid_path.write_text(first)  # left behind by a crash
            self.assertIn("started", stack.start_spec(spec, Path(d)))
            stack.stop_name("server", Path(d))

    def test_opencode_config_keeps_its_permissions(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "opencode.json"
            path.write_text("{}")
            path.chmod(0o600)
            stack.write_opencode_config(stack.default_config(), path)
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)

    def test_opencode_config_includes_provider_and_mcp(self):
        cfg = stack.default_config()
        cfg["main"]["port"] = 8080
        cfg["main"]["model"] = "/models/Qwen3.5-35B-A3B-Q4_K_M.gguf"
        oc = stack.build_opencode_config(cfg, base_dir=Path("/repo"), repo_root=Path("/repo"))
        self.assertEqual(oc["model"], "local/Qwen3.5-35B-A3B-Q4_K_M.gguf")
        self.assertEqual(oc["providers"]["local"]["settings"]["baseURL"], "http://127.0.0.1:8080/v1")
        self.assertEqual(oc["mcp"]["local-ai-tools"]["type"], "local")
        self.assertEqual(oc["mcp"]["local-ai-tools"]["command"], ["/repo/.venv/bin/python", "/repo/app/mcp_server.py"])


if __name__ == "__main__":
    unittest.main()
