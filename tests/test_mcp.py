import asyncio
import hashlib
import http.server
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "app"))
import memory_cli
import mcp_server as server
import web_tool
from doc_tool import read_pdf
from mcp.server.mcpserver.exceptions import ToolError

DIM = 384


def vector(text: str) -> list[float]:
    """Deterministic unit vector: identical text, identical vector."""
    digest = hashlib.sha256(" ".join(text.lower().split()).encode()).digest()
    raw = [digest[i % len(digest)] - 127.5 for i in range(DIM)]
    norm = sum(x * x for x in raw) ** 0.5
    return [x / norm for x in raw]


class FakeModel(http.server.BaseHTTPRequestHandler):
    status = 200

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        reply = {"data": [{"embedding": vector(body["input"])}]}
        self.send_response(FakeModel.status)
        self.end_headers()
        self.wfile.write(json.dumps(reply).encode())

    def log_message(self, format, *args):
        pass


def closed_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class MemoryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), FakeModel)
        cls.port = cls.srv.server_address[1]
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()
        cls.srv.server_close()

    def setUp(self):
        FakeModel.status = 200
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.db = str(Path(self.dir.name) / "memory.db")
        patches = [
            mock.patch.object(memory_cli, "DB_PATH", self.db),
            mock.patch.object(memory_cli, "EMBED_URL", f"http://127.0.0.1:{self.port}/v1/embeddings"),
        ]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)
        conn = memory_cli.connect()
        conn.execute(
            "CREATE TABLE documents (id INTEGER PRIMARY KEY AUTOINCREMENT, "
            "source TEXT NOT NULL, category TEXT NOT NULL, content TEXT NOT NULL)"
        )
        conn.execute(f"CREATE VIRTUAL TABLE vec_items USING vec0(embedding float[{DIM}])")
        conn.commit()
        self.addCleanup(conn.close)
        self.conn = conn

    def save(self, content, **kw):
        return memory_cli.save(self.conn, content, **kw)

    def search(self, query, **kw):
        """Rows of (id, source, category, content, distance)."""
        return memory_cli.search(self.conn, query, **kw)

    def test_commits_skipped_unless_requested(self):
        self.save("a note")
        for i in range(8):
            self.save(f"commit {i}", category="commit", source=f"commit:repo:{i}")
        cats = lambda **kw: {r[2] for r in self.search("commit 1", k=20, **kw)}
        self.assertEqual(cats(), {"general"})
        self.assertEqual(cats(category="commit"), {"commit"})
        self.assertEqual(cats(source="commit:repo"), {"commit"})
        self.assertEqual(cats(category="all"), {"commit", "general"})

    def test_filter_applies_before_k(self):
        for i in range(10):
            self.save(f"filler {i}")
        self.save("needle", category="rare")
        hits = self.search("filler 1", k=1, category="rare")
        self.assertEqual([h[3] for h in hits], ["needle"])

    def test_shared_word_outranks_vector_order(self):
        for i in range(10):
            self.save(f"filler {i}")
        self.save("free hosted runners stall")
        hits = self.search("why do the runners block merging", k=1)
        self.assertEqual([h[3] for h in hits], ["free hosted runners stall"])

    def cli(self, *args, url=None):
        env = {**os.environ, "LOCAL_AI_DB": self.db, "EMBED_URL": url or f"http://127.0.0.1:{self.port}/v1/embeddings"}
        assert memory_cli.__file__
        return subprocess.run(
            [sys.executable, memory_cli.__file__, *args], env=env, capture_output=True, text=True, timeout=30
        )

    def test_cli_search_matches_search(self):
        for i in range(10):
            self.save(f"filler {i}")
        self.save("free hosted runners stall")
        self.save("runners commit", category="commit", source="commit:repo:1")
        query = "why do the runners block merging"
        for extra, kw in (([], {}), (["all"], {"category": "all"}), (["commit"], {"category": "commit"})):
            out = self.cli("search", query, "3", *extra)
            self.assertEqual(out.returncode, 0, out.stderr)
            self.assertEqual(
                [r["id"] for r in json.loads(out.stdout)],
                [r[0] for r in self.search(query, k=3, **kw)],
            )

    def test_cli_embedder_offline(self):
        url = f"http://127.0.0.1:{closed_port()}/v1/embeddings"
        for args in (("search", "x"), ("save", "me", "general", "x")):
            out = self.cli(*args, url=url)
            self.assertEqual((out.returncode, out.stdout), (1, ""))
            self.assertRegex(out.stderr, "embedder offline.*start-ai")
            self.assertNotIn("Traceback", out.stderr)
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM documents").fetchone(), (0,))

    def test_only_qwen3_queries_get_the_instruction(self):
        sent = []
        with mock.patch.object(memory_cli, "get_embedding", sent.append):
            for model in ("embedder-qwen3-0.6b-8bit", "embedder"):
                with mock.patch.object(memory_cli, "EMBED_MODEL", model):
                    memory_cli.embed("q", query=True)
                    memory_cli.embed("saved")
        self.assertEqual(sent, [memory_cli.QUERY_INSTRUCTION + "q", "saved", "q", "saved"])


class ServerTests(unittest.TestCase):
    def test_only_the_page_and_pdf_tools_are_offered(self):
        tools = asyncio.run(server.mcp.list_tools())
        self.assertEqual({t.name for t in tools}, {"fetch_clean_page", "read_pdf"})

    def test_status_lists_the_three_servers(self):
        self.assertEqual(set(json.loads(server.stack_status_resource())), {"main_lm", "router", "embedder"})


class PageTests(unittest.TestCase):
    def test_web_pagination_reassembles_text(self):
        text = "abcdefghij" * 25
        web_tool._cache.clear()
        with mock.patch.object(web_tool, "_extract", return_value=text) as extract:
            got, offset = "", 0
            while offset is not None:
                header, chunk = web_tool.fetch_clean_page("https://x.test", 100, offset).split("\n", 1)
                got += chunk
                offset = int(header.split("next offset=")[1][:-1]) if "next offset=" in header else None
        self.assertEqual(got, text)
        self.assertEqual(extract.call_count, 1)

    def test_web_fetch_refuses_local_addresses(self):
        hits = []

        class Local(FakeModel):
            def do_GET(self):
                hits.append(self.path)
                self.send_response(200)
                self.end_headers()

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Local)
        self.addCleanup(srv.server_close)
        self.addCleanup(srv.shutdown)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        for host in ("127.0.0.1", "localhost"):
            with self.assertRaisesRegex(ToolError, "Could not fetch"):
                server.fetch_clean_page(f"http://{host}:{srv.server_address[1]}/")
        self.assertEqual(hits, [])

    def test_bad_web_and_pdf_input(self):
        with self.assertRaises(ToolError):
            server.fetch_clean_page("file:///etc/passwd")
        with self.assertRaisesRegex(ToolError, "File not found"):
            server.read_pdf("/nonexistent.pdf")
        with tempfile.NamedTemporaryFile(suffix=".pdf") as f:
            f.write(b"not a pdf")
            f.flush()
            with self.assertRaisesRegex(ToolError, "Could not"):
                server.read_pdf(f.name)

    def test_pdf_pages_and_offset(self):
        from pypdf import PdfWriter

        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "blank.pdf"
            writer = PdfWriter()
            writer.add_blank_page(100, 100)
            writer.write(path)
            with self.assertRaisesRegex(ValueError, "No extractable text"):
                read_pdf(str(path))
            with self.assertRaisesRegex(ValueError, "has 1 pages"):
                read_pdf(str(path), start_page=2)
        fake = mock.Mock(pages=[mock.Mock(extract_text=lambda: "x" * 50) for _ in range(3)])
        with mock.patch("doc_tool.PdfReader", return_value=fake), mock.patch.object(Path, "is_file", return_value=True):
            out = read_pdf("a.pdf", max_chars=40, start_page=2)
        self.assertRegex(out.splitlines()[0], r"^\[pages 2-3 of 3; chars 0-40 of \d+; next offset=40\]$")


if __name__ == "__main__":
    unittest.main()
