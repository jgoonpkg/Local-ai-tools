import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

APP = Path(__file__).resolve().parents[1] / "app"
sys.path.insert(0, str(APP))
import local_worker


def names(allowed):
    return {tool for tools in allowed.values() for tool in tools}


class WorkerTests(unittest.TestCase):
    def test_read_only_by_default(self):
        allowed = local_worker.select_tools()
        self.assertFalse(local_worker.WRITE_TOOLS & names(allowed))
        # An empty list would mean "all tools" to the SDK.
        self.assertTrue(all(allowed.values()))

    def test_allow_writes_adds_only_the_write_tools(self):
        extra = names(local_worker.select_tools(True)) - names(local_worker.select_tools())
        self.assertEqual(extra, local_worker.WRITE_TOOLS)

    def test_dangerous_tools_and_overwrites_are_refused(self):
        self.assertFalse({"ask", "delete_memory", "remove_document"} & names(local_worker.select_tools(True)))
        self.assertTrue(local_worker.overwrites({"id": 3}))
        self.assertTrue(local_worker.overwrites({"replace": True}))
        self.assertFalse(local_worker.overwrites({"content": "x"}))

    def test_worker_cannot_fetch_web_pages(self):
        for allow_writes in (False, True):
            self.assertNotIn("fetch_clean_page", names(local_worker.select_tools(allow_writes)))

    def test_model_resolution(self):
        with tempfile.TemporaryDirectory() as d, mock.patch.dict(os.environ, {"LOCAL_WORKER_MODEL": ""}):
            stack = Path(d) / "stack.json"
            stack.write_text(json.dumps({"main": {"model": "/m/from-stack"}}))
            self.assertEqual(local_worker.resolve_model(None, str(stack)), "/m/from-stack")
            self.assertEqual(local_worker.resolve_model("/m/cli", str(stack)), "/m/cli")

    def test_import_needs_no_antigravity(self):
        code = "import sys; sys.path.insert(0, sys.argv[1]); import local_worker; print('google.antigravity' in sys.modules)"
        out = subprocess.run([sys.executable, "-c", code, str(APP)], capture_output=True, text=True)
        self.assertEqual(out.stdout.strip(), "False")


if __name__ == "__main__":
    unittest.main()
