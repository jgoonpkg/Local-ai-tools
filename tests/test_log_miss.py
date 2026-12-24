import json
import stat
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "app"))
import log_miss


class LogMissTests(unittest.TestCase):
    def test_appends_privately_and_refuses_git_repos(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "data" / "misses.jsonl"
            log_miss.log_miss({"kind": "search", "question": "a"}, path)
            log_miss.log_miss({"kind": "read", "question": "b"}, path)
            self.assertEqual([json.loads(x)["question"] for x in path.read_text().splitlines()], ["a", "b"])
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            (Path(tmp) / ".git").mkdir()
            with self.assertRaises(ValueError):
                log_miss.log_miss({}, path)
