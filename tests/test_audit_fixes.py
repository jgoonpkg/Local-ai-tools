import asyncio
import json
import sqlite3
import struct
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from starlette.applications import Starlette
from starlette.middleware.cors import CORSMiddleware
from starlette.responses import PlainTextResponse
from starlette.routing import Route

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "app"))
import memory_cli
import mlx_server
import stack


class BrowserAccessTests(unittest.TestCase):
    def request(self, app, method, headers):
        sent = []

        async def receive():
            return {"type": "http.request", "body": b"", "more_body": False}

        async def send(message):
            sent.append(message)

        scope = {"type": "http", "method": method, "path": "/", "query_string": b"", "headers": headers}
        asyncio.run(app(scope, receive, send))
        return sent[0]["status"], dict(sent[0]["headers"])

    def test_websites_are_refused_and_local_tools_are_not(self):
        app = Starlette(routes=[Route("/", lambda r: PlainTextResponse("ok"), methods=["GET", "POST"])])
        app.add_middleware(CORSMiddleware, allow_origins=["*"], allow_methods=["*"])
        mlx_server.lock_down(app)
        evil = [(b"origin", b"https://evil.example"), (b"access-control-request-method", b"POST")]
        for method in ("OPTIONS", "POST", "GET"):
            status, headers = self.request(app, method, evil)
            self.assertEqual(status, 403)
            self.assertNotIn(b"access-control-allow-origin", headers)
        self.assertEqual(self.request(app, "POST", [])[0], 200)


class EmbedderTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.stack = Path(tmp.name) / "stack.json"
        self.db = str(Path(tmp.name) / "memory.db")
        for patch in (
            mock.patch.dict("os.environ", {"LOCAL_AI_CONFIG": str(self.stack)}),
            mock.patch.object(memory_cli, "DB_PATH", self.db),
            mock.patch.object(memory_cli, "EMBED_URL", None),
            mock.patch.object(memory_cli, "EMBED_MODEL", None),
            mock.patch.object(memory_cli, "get_embedding", self.fake_embedding),
        ):
            patch.start()
            self.addCleanup(patch.stop)
        self.dim = 4
        self.use("/m/old", 8082)

    def use(self, model, port):
        self.stack.write_text(json.dumps({"embedder": {"model": model, "port": port}}))

    def fake_embedding(self, text):
        return struct.pack(f"{self.dim}f", *[1.0] * self.dim)

    def saved(self):
        conn = memory_cli.connect()
        self.addCleanup(conn.close)
        conn.execute("CREATE TABLE documents (id INTEGER PRIMARY KEY, source TEXT, category TEXT, content TEXT)")
        conn.execute("CREATE VIRTUAL TABLE vec_items USING vec0(embedding float[384])")
        blob = memory_cli.embed("note")
        memory_cli.check_model(conn, blob)  # empty, so it takes the embedder's size
        conn.execute("INSERT INTO documents VALUES (1, 's', 'general', 'note')")
        conn.execute("INSERT INTO vec_items(rowid, embedding) VALUES (1, ?)", (blob,))
        conn.commit()
        return conn

    def test_model_and_port_follow_stack_json(self):
        self.assertEqual(
            (memory_cli.embed_model(), memory_cli.embed_url()), ("/m/old", "http://127.0.0.1:8082/v1/embeddings")
        )
        self.use("/m/new", 9000)
        self.assertEqual(
            (memory_cli.embed_model(), memory_cli.embed_url()), ("/m/new", "http://127.0.0.1:9000/v1/embeddings")
        )

    def test_other_embedder_is_refused_until_reindex(self):
        conn = self.saved()
        for model, dim in (("/m/same-size", 4), ("/m/bigger", 8)):
            self.use(model, 8082)
            self.dim = dim
            with self.assertRaises(memory_cli.ModelMismatch):
                memory_cli.nearest(conn, memory_cli.embed("q"), 1, "", [])
        self.assertEqual(memory_cli.reindex(conn), 1)
        self.assertEqual(memory_cli.nearest(conn, memory_cli.embed("q"), 1, "", [])[0][0], 1)

    def test_failed_reindex_keeps_the_old_vectors(self):
        conn = self.saved()
        before = conn.execute("SELECT embedding FROM vec_items").fetchall()
        self.use("/m/bigger", 8082)
        self.dim = 8

        def wrong_size(c, dim):
            c.execute("CREATE VIRTUAL TABLE vec_items USING vec0(embedding float[2])")

        with mock.patch.object(memory_cli, "_create_vectors", wrong_size):
            with self.assertRaises(sqlite3.Error):
                memory_cli.reindex(conn)
        self.assertEqual(conn.execute("SELECT embedding FROM vec_items").fetchall(), before)
        self.assertEqual(conn.execute("SELECT value FROM meta").fetchone()[0], "old")


class StackTests(unittest.TestCase):
    def test_half_filled_extras_are_skipped(self):
        cfg = stack.default_config()
        cfg["extra"] = [
            {"model": "", "port": 8083},
            {"model": "  ", "port": 8084},
            {"model": "/m/a"},
            {"model": "/m/b", "port": 0},
            {"model": "/m/ok", "port": 8085},
        ]
        for os_name, arch in (("Darwin", "arm64"), ("Linux", "x86_64")):
            _, specs = stack.plan_processes(os_name, arch, cfg, python_exe="/py")
            self.assertEqual([s.name for s in specs if s.name.startswith("extra")], ["extra-8085"])

    def test_mlx_servers_start_through_the_wrapper(self):
        _, specs = stack.plan_processes("Darwin", "arm64", stack.default_config(), python_exe="/py")
        self.assertEqual({s.cmd[1] for s in specs}, {stack.MLX_SERVER})

    def test_stop_covers_every_pid_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            logs = Path(tmp)
            for name in ("server", "router", "extra-8083"):
                (logs / f"{name}.pid").write_text("1")
            config = logs / "stack.json"
            cfg = stack.default_config()
            cfg["logs_dir"] = tmp
            cfg["router"]["enabled"] = False
            config.write_text(json.dumps(cfg))
            with (
                mock.patch.object(stack, "stop_name", lambda name, _: name) as _,
                mock.patch.object(sys, "argv", ["stack.py", "stop", "--config", str(config)]),
                mock.patch("builtins.print") as printed,
            ):
                self.assertEqual(stack.main(), 0)
            self.assertEqual(printed.call_args.args[0].split("\n"), ["extra-8083", "router", "server"])
