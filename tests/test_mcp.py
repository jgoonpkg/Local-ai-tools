import hashlib
import http.server
import json
import os
import socket
import struct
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
    answer = "Tabs are preferred [#1]."

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path.endswith("/embeddings"):
            reply = {"data": [{"embedding": vector(body["input"])}]}
        else:
            reply = {"choices": [{"message": {"content": FakeModel.answer}}]}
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
            mock.patch.object(server, "_main_model_and_port", lambda: ("fake", self.port)),
        ]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)
        conn = memory_cli.connect()
        conn.execute("CREATE TABLE documents (id INTEGER PRIMARY KEY AUTOINCREMENT, "
                     "source TEXT NOT NULL, category TEXT NOT NULL, content TEXT NOT NULL)")
        conn.execute(f"CREATE VIRTUAL TABLE vec_items USING vec0(embedding float[{DIM}])")
        conn.commit()
        conn.close()

    def save(self, content, **kw):
        return json.loads(server.save_memory(content, **kw))

    def vectors(self, rowid):
        conn = memory_cli.connect()
        try:
            return conn.execute("SELECT embedding FROM vec_items WHERE rowid = ?", (rowid,)).fetchall()
        finally:
            conn.close()

    def test_duplicate_is_not_saved_twice(self):
        first = self.save("I prefer tabs")
        again = self.save("  I   prefer tabs ")
        self.assertEqual(again, {"status": "duplicate", "id": first["id"]})

    def test_update_by_id_keeps_metadata_and_reembeds(self):
        mid = self.save("old", category="pref", source="me")["id"]
        self.assertEqual(self.save("new", id=mid)["status"], "updated")
        (row,) = json.loads(server.list_memories())["memories"]
        self.assertEqual((row["content"], row["category"], row["source"]), ("new", "pref", "me"))
        ((blob,),) = self.vectors(mid)
        self.assertAlmostEqual(struct.unpack(f"{DIM}f", blob)[0], vector("new")[0], places=5)

    def test_commits_skipped_unless_requested(self):
        self.save("a note")
        for i in range(8):
            self.save(f"commit {i}", category="commit", source=f"commit:repo:{i}")
        cats = lambda **kw: {r["category"] for r in json.loads(server.search_memory("commit 1", k=20, **kw))}
        self.assertEqual(cats(), {"general"})
        self.assertEqual(cats(category="commit"), {"commit"})
        self.assertEqual(cats(source="commit:repo"), {"commit"})
        self.assertEqual(cats(category="all"), {"commit", "general"})

    def test_filter_applies_before_k(self):
        for i in range(10):
            self.save(f"filler {i}")
        self.save("needle", category="rare")
        hits = json.loads(server.search_memory("filler 1", k=1, category="rare"))
        self.assertEqual([h["content"] for h in hits], ["needle"])

    def test_shared_word_outranks_vector_order(self):
        for i in range(10):
            self.save(f"filler {i}")
        self.save("free hosted runners stall")
        hits = json.loads(server.search_memory("why do the runners block merging", k=1))
        self.assertEqual([h["content"] for h in hits], ["free hosted runners stall"])

    def cli(self, *args, url=None):
        env = {**os.environ, "LOCAL_AI_DB": self.db,
               "EMBED_URL": url or f"http://127.0.0.1:{self.port}/v1/embeddings"}
        assert memory_cli.__file__
        return subprocess.run([sys.executable, memory_cli.__file__, *args], env=env,
                              capture_output=True, text=True, timeout=30)

    def test_cli_search_matches_search_memory(self):
        for i in range(10):
            self.save(f"filler {i}")
        self.save("free hosted runners stall")
        self.save("runners commit", category="commit", source="commit:repo:1")
        query = "why do the runners block merging"
        for extra, kw in (([], {}), (["all"], {"category": "all"}), (["commit"], {"category": "commit"})):
            out = self.cli("search", query, "3", *extra)
            self.assertEqual(out.returncode, 0, out.stderr)
            self.assertEqual([r["id"] for r in json.loads(out.stdout)],
                             [r["id"] for r in json.loads(server.search_memory(query, k=3, **kw))])

    def test_cli_embedder_offline(self):
        url = f"http://127.0.0.1:{closed_port()}/v1/embeddings"
        for args in (("search", "x"), ("save", "me", "general", "x")):
            out = self.cli(*args, url=url)
            self.assertEqual((out.returncode, out.stdout), (1, ""))
            self.assertRegex(out.stderr, "embedder offline.*start-ai")
            self.assertNotIn("Traceback", out.stderr)
        self.assertEqual(json.loads(server.list_memories())["memories"], [])

    def test_list_pagination(self):
        for i in range(5):
            self.save(f"n{i}")
        page = json.loads(server.list_memories(limit=2))
        nxt = json.loads(server.list_memories(limit=10, before_id=page["next_before_id"]))
        self.assertEqual(len(page["memories"]) + len(nxt["memories"]), 5)
        self.assertIsNone(nxt["next_before_id"])

    def test_bad_input(self):
        for call in (lambda: server.save_memory("  "), lambda: server.search_memory(""),
                     lambda: server.search_memory("x", k=0), lambda: server.save_memory("x", id=99),
                     lambda: server.delete_memory(99), lambda: server.ask("  "),
                     lambda: server.ask("anything")):  # empty database
            with self.assertRaises(ToolError):
                call()

    def test_only_qwen3_queries_get_the_instruction(self):
        sent = []
        with mock.patch.object(memory_cli, "get_embedding", sent.append):
            for model in ("embedder-qwen3-0.6b-8bit", "embedder"):
                with mock.patch.object(memory_cli, "EMBED_MODEL", model):
                    memory_cli.embed("q", query=True)
                    memory_cli.embed("saved")
        self.assertEqual(sent, [memory_cli.QUERY_INSTRUCTION + "q", "saved", "q", "saved"])

    def test_embedder_offline(self):
        self.save("kept")
        with mock.patch.object(memory_cli, "EMBED_URL", f"http://127.0.0.1:{closed_port()}/v1/embeddings"):
            for call in (lambda: server.save_memory("x"), lambda: server.search_memory("x"),
                         lambda: server.ask("x")):
                with self.assertRaisesRegex(ToolError, "embedder offline.*start-ai"):
                    call()
            self.assertIn("kept", server.list_memories())

    def test_ask_cites_ids_and_reports_model_offline(self):
        mid = self.save("I prefer tabs")["id"]
        self.save("unrelated")
        with mock.patch.object(FakeModel, "answer", f"Tabs [#{mid}]."):
            self.assertTrue(server.ask("indentation?").endswith(f"\nsources: #{mid}"))
        with mock.patch.object(FakeModel, "answer", "No idea."):
            self.assertIn("retrieved, none cited:", server.ask("indentation?"))
        with mock.patch.object(server, "_main_model_and_port", lambda: ("fake", closed_port())):
            with self.assertRaisesRegex(ToolError, "main model offline.*start-ai"):
                server.ask("indentation?")

    def test_abstention_drops_stray_citations(self):
        mid = self.save("I prefer tabs")["id"]
        stray = f"No, the sources do not contain that; verify.sh is mentioned [#{mid}]."
        with mock.patch.object(FakeModel, "answer", stray):
            self.assertEqual(server.ask("tests?"),
                             "No, the sources do not contain that; verify.sh is mentioned."
                             f"\nretrieved, none cited: #{mid}")

    def test_missing_database_is_not_created(self):
        missing = str(Path(self.dir.name) / "nope.db")
        with mock.patch.object(memory_cli, "DB_PATH", missing):
            with self.assertRaisesRegex(ToolError, "init_db"):
                server.list_memories()
            self.assertIn("db_error", json.loads(server.stack_status_resource()))
            self.assertIn("error", json.loads(server.recent_memories_resource()))
        self.assertFalse(os.path.exists(missing))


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
