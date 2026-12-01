import http.server
import json
import sys
import tempfile
import threading
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "app"))
import stack_cli


class TestStackCLI(unittest.TestCase):
    def test_macos_arm64_uses_mlx_and_127(self):
        cfg = stack_cli.default_config()
        backend, specs = stack_cli.plan_processes("Darwin", "arm64", cfg, python_exe="/py")
        self.assertEqual(backend, "mlx")
        self.assertEqual([s.port for s in specs], [8080, 8081, 8082])
        self.assertIn("127.0.0.1", specs[0].cmd)
        self.assertIn("--max-kv-size", specs[0].cmd)
        self.assertIn("--embedding-model", specs[2].cmd)

    def test_linux_uses_llama_cpp_with_np1_and_ngl(self):
        cfg = stack_cli.default_config()
        cfg["allow_lan"] = True
        cfg["ngl"] = 42
        backend, specs = stack_cli.plan_processes("Linux", "x86_64", cfg)
        self.assertEqual(backend, "llama_cpp")
        self.assertEqual(specs[0].cmd[0], "llama-server")
        self.assertIn("0.0.0.0", specs[0].cmd)
        self.assertIn("-np", specs[0].cmd)
        self.assertIn("42", specs[0].cmd)
        self.assertIn("--embeddings", specs[2].cmd)

    def test_external_spawns_nothing(self):
        cfg = stack_cli.default_config()
        cfg["backend"] = "external"
        backend, specs = stack_cli.plan_processes("Linux", "x86_64", cfg)
        self.assertEqual(backend, "external")
        self.assertEqual(specs, [])

    def test_invalid_config_version_raises(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "stack.json"
            p.write_text(json.dumps({"version": 99}))
            with self.assertRaises(ValueError):
                stack_cli.load_config(p)

    def test_health_200_and_503(self):
        class Handler(http.server.BaseHTTPRequestHandler):
            code = 503
            def do_GET(self):
                self.send_response(Handler.code)
                self.end_headers()
            def log_message(self, *args): pass

        srv = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        port = srv.server_address[1]
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            self.assertEqual(stack_cli.check_health(port, timeout=1.0), "loading")
            Handler.code = 200
            self.assertEqual(stack_cli.check_health(port, timeout=1.0), "ready")
        finally:
            srv.shutdown()
            srv.server_close()


if __name__ == "__main__":
    unittest.main()
