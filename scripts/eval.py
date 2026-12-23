#!/usr/bin/env python3
"""Retrieval and grounding evaluation harness for local-ai-tools."""
from __future__ import annotations

import argparse
import hashlib
import http.server
import json
import math
import re
import statistics
import sys
import tempfile
import threading
import time
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
APP_DIR = ROOT / "app"
if str(APP_DIR) not in sys.path:
    sys.path.insert(0, str(APP_DIR))

import init_db
import mcp_server as server
import memory_cli

DIM = 384
TOKEN_RE = re.compile(r"[a-z0-9_.:/-]+")


def lexical_vector(text: str, dim: int = DIM) -> list[float]:
    """Deterministic L2-normalized token + char-trigram hash embedding for offline fixture evals."""
    vec = [0.0] * dim
    tokens = TOKEN_RE.findall(text.lower())
    for tok in tokens:
        h = int.from_bytes(hashlib.blake2b(tok.encode(), digest_size=8).digest(), "little")
        idx = h % dim
        sign = 1.0 if ((h >> 16) & 1) else -1.0
        vec[idx] += sign * 2.0
        if len(tok) >= 4:
            for i in range(len(tok) - 2):
                tri = tok[i : i + 3]
                th = int.from_bytes(hashlib.blake2b(tri.encode(), digest_size=8).digest(), "little")
                vec[th % dim] += (1.0 if ((th >> 16) & 1) else -1.0) * 0.5
    norm = math.sqrt(sum(x * x for x in vec))
    if norm == 0.0:
        return [1.0 / math.sqrt(dim)] * dim
    return [x / norm for x in vec]


def _make_fixture_handler(id_to_content: dict[int, str]):
    class FixtureHandler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            body = json.loads(self.rfile.read(length))
            if self.path.endswith("/embeddings"):
                reply = {"data": [{"embedding": lexical_vector(body["input"])}]}
            else:
                user_msg = body["messages"][-1]["content"]
                q_part = user_msg.split("Question:", 1)[-1].strip().lower()
                q_tokens = set(TOKEN_RE.findall(q_part))
                best_id, best_score, best_text = None, 0.0, ""
                for line in user_msg.splitlines():
                    m = re.match(r"^\[#(\d+)\]\s+\([^)]*\)\s+(.*)$", line)
                    if not m:
                        continue
                    cid = int(m.group(1))
                    ctext = m.group(2)
                    ctokens = set(TOKEN_RE.findall(ctext.lower()))
                    overlap = len(q_tokens & ctokens) / max(1, len(q_tokens))
                    if overlap > best_score:
                        best_id, best_score, best_text = cid, overlap, ctext
                if best_id is not None and best_score >= 0.25:
                    answer = f"{best_text} [#{best_id}]"
                else:
                    answer = "The provided sources do not contain the answer to that question."
                reply = {"choices": [{"message": {"content": answer}}]}
            raw = json.dumps(reply).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def log_message(self, format, *args):
            pass

    return FixtureHandler


def load_jsonl(path: Path) -> list[dict]:
    rows = []
    with path.open(encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if line:
                rows.append(json.loads(line))
    return rows


def seed_fixture_db(db_path: str, corpus: list[dict], dim: int = DIM) -> tuple[dict[str, int], dict[int, str]]:
    conn = memory_cli.connect()
    conn.execute(
        "CREATE TABLE documents (id INTEGER PRIMARY KEY AUTOINCREMENT, "
        "source TEXT NOT NULL, category TEXT NOT NULL, content TEXT NOT NULL)"
    )
    conn.execute(f"CREATE VIRTUAL TABLE vec_items USING vec0(embedding float[{dim}])")
    conn.commit()
    conn.close()

    key_to_id: dict[str, int] = {}
    id_to_key: dict[int, str] = {}
    for row in corpus:
        res = json.loads(server.save_memory(row["content"], source=row["source"], category=row["category"]))
        mid = int(res["id"])
        key_to_id[row["key"]] = mid
        id_to_key[mid] = row["key"]
    return key_to_id, id_to_key


def percentile(values: list[float], pct: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    idx = min(len(ordered) - 1, max(0, int(round((pct / 100.0) * (len(ordered) - 1)))))
    return round(ordered[idx], 2)


def evaluate_case(case: dict, key_to_id: dict[str, int], id_to_key: dict[int, str],
                  default_k: int, run_ask: bool) -> dict:
    k = int(case.get("k", default_k))
    category = case.get("category")
    source = case.get("source")
    expected_keys = list(case.get("expected_keys", []))
    expected_ids = {key_to_id[ek] for ek in expected_keys if ek in key_to_id}
    skip_recall = bool(case.get("skip_recall", False))
    forbid_categories = set(case.get("forbid_categories", []))
    require_category = case.get("require_category")
    require_source_prefix = case.get("require_source_prefix")

    t0 = time.perf_counter()
    hits = json.loads(server.search_memory(case["query"], k=k, category=category, source=source))
    latency_ms = (time.perf_counter() - t0) * 1000.0

    hit_ids = [int(h["id"]) for h in hits]
    hit_keys = [id_to_key.get(i, str(i)) for i in hit_ids]

    filter_ok = True
    for h in hits:
        if h["category"] in forbid_categories:
            filter_ok = False
        if require_category and h["category"] != require_category:
            filter_ok = False
        if require_source_prefix and not h["source"].startswith(require_source_prefix):
            filter_ok = False

    hit1 = None
    hitk = None
    rr = None
    if not skip_recall and expected_ids:
        hit1 = hit_ids[0] in expected_ids if hit_ids else False
        hitk = any(i in expected_ids for i in hit_ids)
        rr = 0.0
        for rank, hid in enumerate(hit_ids, start=1):
            if hid in expected_ids:
                rr = 1.0 / rank
                break

    ask_result = None
    # ask_live_only: the fixture model only matches words, so it cannot judge these answers.
    if run_ask and source is None:
        t1 = time.perf_counter()
        raw_answer = server.ask(case["query"], k=k, category=category)
        ask_ms = (time.perf_counter() - t1) * 1000.0
        cited_ids = [int(x) for x in re.findall(r"#(\d+)(?!\d)", raw_answer.split("\nsources:")[0].split("\nretrieved, none cited:")[0])]
        retrieved_set = set(hit_ids)
        ungrounded = [cid for cid in cited_ids if cid not in retrieved_set]
        expect_abstain = bool(case.get("expect_abstain", False))
        if expect_abstain:
            citation_ok = len(cited_ids) == 0 and len(ungrounded) == 0
        else:
            citation_ok = (len(ungrounded) == 0) and (
                not expected_ids or any(cid in expected_ids for cid in cited_ids)
            )
        must_include = case.get("must_include", [])
        substr_ok = True if expect_abstain else all(s.lower() in raw_answer.lower() for s in must_include)
        ask_result = {
            "cited_ids": cited_ids,
            "ungrounded_ids": ungrounded,
            "citation_ok": citation_ok,
            "substr_ok": substr_ok,
            "latency_ms": round(ask_ms, 2),
            "answer_preview": raw_answer.splitlines()[0][:140],
        }

    passed = filter_ok
    if hitk is not None:
        passed = passed and hitk
    if ask_result is not None:
        passed = passed and ask_result["citation_ok"] and ask_result["substr_ok"]

    return {
        "id": case["id"],
        "passed": passed,
        "filter_ok": filter_ok,
        "hit_at_1": hit1,
        "hit_at_k": hitk,
        "reciprocal_rank": rr,
        "hit_keys": hit_keys,
        "expected_keys": expected_keys,
        "latency_ms": round(latency_ms, 2),
        "ask": ask_result,
    }


def aggregate_metrics(results: list[dict], run_ask: bool) -> dict:
    recall_cases = [r for r in results if r["hit_at_k"] is not None]
    latencies = [r["latency_ms"] for r in results]
    metrics = {
        "total_cases": len(results),
        "passed_cases": sum(1 for r in results if r["passed"]),
        "pass_rate": round(sum(1 for r in results if r["passed"]) / max(1, len(results)), 4),
        "hit_at_1": round(sum(1 for r in recall_cases if r["hit_at_1"]) / max(1, len(recall_cases)), 4),
        "hit_at_k": round(sum(1 for r in recall_cases if r["hit_at_k"]) / max(1, len(recall_cases)), 4),
        "mrr": round(statistics.mean(r["reciprocal_rank"] for r in recall_cases), 4) if recall_cases else 0.0,
        "filter_accuracy": round(sum(1 for r in results if r["filter_ok"]) / max(1, len(results)), 4),
        "p50_ms": percentile(latencies, 50),
        "p95_ms": percentile(latencies, 95),
    }
    if run_ask:
        ask_cases = [r["ask"] for r in results if r["ask"] is not None]
        metrics["ask_citation_accuracy"] = round(
            sum(1 for a in ask_cases if a["citation_ok"]) / max(1, len(ask_cases)), 4
        )
        metrics["ask_substr_accuracy"] = round(
            sum(1 for a in ask_cases if a["substr_ok"]) / max(1, len(ask_cases)), 4
        )
        metrics["ask_ungrounded_total"] = sum(len(a["ungrounded_ids"]) for a in ask_cases)
    return metrics


def compare_baselines(current: dict, baseline: dict, max_drop: float) -> tuple[list[dict], bool]:
    keys = ["pass_rate", "hit_at_1", "hit_at_k", "mrr", "filter_accuracy"]
    if "ask_citation_accuracy" in current["metrics"] and "ask_citation_accuracy" in baseline["metrics"]:
        keys.extend(["ask_citation_accuracy", "ask_substr_accuracy"])
    deltas = []
    regressed = False
    for k in keys:
        cur_v = float(current["metrics"].get(k, 0.0))
        base_v = float(baseline["metrics"].get(k, 0.0))
        diff = round(cur_v - base_v, 4)
        bad = diff < -max_drop
        if bad:
            regressed = True
        deltas.append({"metric": k, "baseline": base_v, "current": cur_v, "delta": diff, "regressed": bad})
    return deltas, regressed


def run_eval(args: argparse.Namespace) -> tuple[dict, int]:
    corpus = load_jsonl(Path(args.corpus))
    golden = load_jsonl(Path(args.golden))

    srv = None
    with tempfile.TemporaryDirectory() as tmp:
        patches = []
        if args.mode == "fixture":
            db_path = str(Path(tmp) / "eval_memory.db")
            srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _make_fixture_handler({}))
            port = srv.server_address[1]
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            patches = [
                mock.patch.object(memory_cli, "DB_PATH", db_path),
                mock.patch.object(memory_cli, "EMBED_URL", f"http://127.0.0.1:{port}/v1/embeddings"),
                mock.patch.object(server, "_main_model_and_port", lambda: ("fixture", port)),
            ]
        elif args.live_db:
            patches = [mock.patch.object(memory_cli, "DB_PATH", args.live_db)]
        else:
            db_path = str(Path(tmp) / "eval_live_fixture.db")
            patches = [mock.patch.object(memory_cli, "DB_PATH", db_path)]

        for p in patches:
            p.start()
        try:
            if args.mode == "fixture" or not args.live_db:
                dim = DIM if args.mode == "fixture" else init_db.embedding_dim()
                key_to_id, id_to_key = seed_fixture_db(memory_cli.DB_PATH, corpus, dim)
            else:
                key_to_id, id_to_key = {}, {}
                conn = memory_cli.connect()
                try:
                    for row in conn.execute("SELECT id, source, content FROM documents"):
                        id_to_key[int(row[0])] = row[1]
                finally:
                    conn.close()

            results = [evaluate_case(c, key_to_id, id_to_key, args.k,
                                     args.ask and not (args.mode == "fixture" and c.get("ask_live_only")))
                       for c in golden]
            metrics = aggregate_metrics(results, args.ask)
        finally:
            for p in reversed(patches):
                p.stop()
            if srv is not None:
                srv.shutdown()
                srv.server_close()

    report = {
        "timestamp": datetime.now(timezone.utc).isoformat(),
        "mode": args.mode,
        "k": args.k,
        "ask": args.ask,
        "corpus_size": len(corpus),
        "metrics": metrics,
        "cases": results,
    }

    exit_code = 0
    if args.save_baseline:
        out = Path(args.save_baseline)
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    if args.compare:
        baseline = json.loads(Path(args.compare).read_text(encoding="utf-8"))
        deltas, regressed = compare_baselines(report, baseline, args.max_drop)
        report["comparison"] = deltas
        if regressed:
            exit_code = 1

    return report, exit_code


def print_report(report: dict) -> None:
    m = report["metrics"]
    print(f"=== local-ai eval ({report['mode']}, k={report['k']}, ask={report['ask']}) ===")
    print(f"cases:   {m['passed_cases']}/{m['total_cases']} passed ({m['pass_rate'] * 100:.1f}%)")
    print(f"recall:  Hit@1={m['hit_at_1']:.3f}  Hit@K={m['hit_at_k']:.3f}  MRR={m['mrr']:.3f}")
    print(f"filters: {m['filter_accuracy']:.3f}   latency: p50={m['p50_ms']}ms  p95={m['p95_ms']}ms")
    if "ask_citation_accuracy" in m:
        print(
            f"ask:     cite_ok={m['ask_citation_accuracy']:.3f}  "
            f"substr_ok={m['ask_substr_accuracy']:.3f}  "
            f"ungrounded={m['ask_ungrounded_total']}"
        )
    failed = [c for c in report["cases"] if not c["passed"]]
    if failed:
        print("\nFailed cases:")
        for c in failed:
            print(f"  - {c['id']}: got={c['hit_keys']} exp={c['expected_keys']} filter_ok={c['filter_ok']}")
    if "comparison" in report:
        print("\nBaseline comparison:")
        for d in report["comparison"]:
            flag = " [REGRESSION]" if d["regressed"] else ""
            print(f"  {d['metric']:<22} {d['baseline']:.4f} -> {d['current']:.4f} ({d['delta']:+.4f}){flag}")


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Evaluate local-ai retrieval and grounded ask accuracy.")
    p.add_argument("--mode", choices=("fixture", "live"), default="fixture")
    p.add_argument("--live-db", default=None, help="Optional existing SQLite memory DB for --mode live")
    p.add_argument("--corpus", default=str(ROOT / "evals/corpus.jsonl"))
    p.add_argument("--golden", default=str(ROOT / "evals/golden.jsonl"))
    p.add_argument("--k", type=int, default=3)
    p.add_argument("--ask", action="store_true", help="Also evaluate mcp_server.ask citations and abstention")
    p.add_argument("--save-baseline", default=None)
    p.add_argument("--compare", default=None)
    p.add_argument("--max-drop", type=float, default=0.05)
    p.add_argument("--json", action="store_true")
    return p.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    report, exit_code = run_eval(args)
    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print_report(report)
    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
