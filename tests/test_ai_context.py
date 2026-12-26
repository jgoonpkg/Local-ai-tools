import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "bin" / "ai-context"


class AiContextTests(unittest.TestCase):
    def test_opencode_config_is_not_printed(self):
        with tempfile.TemporaryDirectory() as home:
            config = Path(home) / ".config" / "opencode"
            config.mkdir(parents=True)
            (config / "opencode.jsonc").write_text('{"apiKey": "sk-fake-secret"}\n')
            out = subprocess.run(
                ["bash", str(SCRIPT)],
                env={"HOME": home, "PATH": "/usr/bin:/bin"},
                capture_output=True,
                text=True,
                timeout=60,
            ).stdout
        self.assertIn("RECENT SERVER LOGS", out)
        self.assertNotIn("sk-fake-secret", out)


if __name__ == "__main__":
    unittest.main()
