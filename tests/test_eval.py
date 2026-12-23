import argparse
import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import eval as eval_mod


class EvalHarnessTests(unittest.TestCase):
    def test_lexical_vector_is_unit_length_and_separates_topics(self):
        a = eval_mod.lexical_vector("HarborGame SKNode speed collision")
        b = eval_mod.lexical_vector("SKNode.speed collision in HarborGame")
        c = eval_mod.lexical_vector("GitHub Actions gitleaks osv-scanner")
        norm = sum(x * x for x in a) ** 0.5
        self.assertAlmostEqual(norm, 1.0, places=5)
        dot_ab = sum(x * y for x, y in zip(a, b))
        dot_ac = sum(x * y for x, y in zip(a, c))
        self.assertGreater(dot_ab, dot_ac)

    def test_fixture_eval_end_to_end_and_ask(self):
        args = eval_mod.parse_args(["--mode", "fixture", "--ask", "--k", "3"])
        report, code = eval_mod.run_eval(args)
        self.assertEqual(code, 0)
        m = report["metrics"]
        self.assertEqual(m["filter_accuracy"], 1.0)
        self.assertGreaterEqual(m["hit_at_k"], 0.9)
        self.assertEqual(m["ask_ungrounded_total"], 0)
        self.assertGreaterEqual(m["ask_citation_accuracy"], 0.9)

    def test_baseline_save_compare_and_regression_exit_code(self):
        with tempfile.TemporaryDirectory() as tmp:
            base_path = Path(tmp) / "baseline.json"
            save_args = eval_mod.parse_args(["--mode", "fixture", "--ask", "--save-baseline", str(base_path)])
            report, code = eval_mod.run_eval(save_args)
            self.assertEqual(code, 0)
            self.assertTrue(base_path.is_file())

            cmp_args = eval_mod.parse_args(["--mode", "fixture", "--ask", "--compare", str(base_path)])
            _, cmp_code = eval_mod.run_eval(cmp_args)
            self.assertEqual(cmp_code, 0)

            worse = {"metrics": {**report["metrics"], "hit_at_k": 0.5}}
            deltas, regressed = eval_mod.compare_baselines(worse, report, max_drop=0.05)
            self.assertTrue(regressed)
            hit_delta = next(d for d in deltas if d["metric"] == "hit_at_k")
            self.assertTrue(hit_delta["regressed"])


if __name__ == "__main__":
    unittest.main()
