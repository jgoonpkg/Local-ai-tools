import http.client
import json
import os
import re
import sqlite3
import struct
import sys
import urllib.error
import urllib.request
from pathlib import Path
import sqlite_vec

DB_PATH = os.environ.get("LOCAL_AI_DB", str(Path.home() / "local-ai" / "vectordb" / "memory.db"))
EMBED_URL = os.environ.get("EMBED_URL", "http://localhost:8082/v1/embeddings")


def configured_embedder() -> str:
    """The embedder named in stack.json, so memory follows a model switch."""
    default = str(Path.home() / "local-ai" / "models" / "embedder")
    try:
        cfg = json.loads((Path.home() / ".config" / "local-ai" / "stack.json").read_text())
        return str(Path(cfg["embedder"]["model"]).expanduser())
    except (OSError, ValueError, KeyError, TypeError):
        return default


EMBED_MODEL = os.environ.get("EMBED_MODEL") or configured_embedder()
# Qwen3 embedders are trained to see this line on queries only, never on stored text.
QUERY_INSTRUCTION = "Instruct: Given a search query, retrieve relevant passages that answer the query\nQuery:"
START_HINT = "run ~/local-ai/bin/start-ai, then retry"
STOPWORDS = frozenset("a an and are be by can do does for from how i in is it my of on or should shouldn "
                      "t the to what when which why with".split())

def get_embedding(text: str):
    req = urllib.request.Request(
        EMBED_URL,
        data=json.dumps({"model": EMBED_MODEL, "input": text}).encode("utf-8"),
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=15) as resp:
        vec = json.loads(resp.read().decode("utf-8"))["data"][0]["embedding"]
    return struct.pack(f"{len(vec)}f", *vec)

def connect():
    conn = sqlite3.connect(DB_PATH)
    conn.enable_load_extension(True)
    sqlite_vec.load(conn)
    conn.enable_load_extension(False)
    return conn

class EmbedderError(RuntimeError):
    pass


def embed(text: str, query: bool = False) -> bytes:
    url = EMBED_URL
    if query and "qwen3" in Path(EMBED_MODEL).name.lower():
        text = QUERY_INSTRUCTION + text
    try:
        return get_embedding(text)
    except urllib.error.HTTPError as exc:
        raise EmbedderError(f"embedder at {url} returned HTTP {exc.code}; it may still be loading, retry shortly") from exc
    except (OSError, http.client.HTTPException) as exc:
        raise EmbedderError(f"embedder offline at {url}; {START_HINT}") from exc
    except (ValueError, KeyError, IndexError, TypeError, struct.error) as exc:
        raise EmbedderError(f"embedder at {url} sent an unexpected response: {exc!r}") from exc


def scope(category: str | None, source: str | None, skip_commits: bool) -> tuple[str, list]:
    """SQL filter for the documents table (alias d). category "all" disables the commit default."""
    clauses, params = [], []
    if category and category != "all":
        clauses.append("d.category = ?")
        params.append(category)
    if source:
        clauses.append("substr(d.source, 1, length(?)) = ?")
        params += [source, source]
    if skip_commits and not category and not (source or "").startswith("commit"):
        clauses.append("d.category != 'commit'")
    return ("WHERE " + " AND ".join(clauses)) if clauses else "", params


def _word_ranks(rows: list, query: str) -> dict[int, int]:
    """BM25 rank (1 = best) of each row sharing a meaningful word with the query."""
    words = [w for w in re.findall(r"\w+", query.lower()) if w not in STOPWORDS]
    if not words:
        return {}
    # shortcut: indexes the scoped rows on every query; persist an FTS table if memory grows past thousands.
    index = sqlite3.connect(":memory:")
    try:
        index.execute("CREATE VIRTUAL TABLE f USING fts5(content)")
        index.executemany("INSERT INTO f(rowid, content) VALUES (?, ?)", [(r[0], r[3]) for r in rows])
        hits = index.execute("SELECT rowid FROM f WHERE f MATCH ? ORDER BY bm25(f)",
                             (" OR ".join(f'"{w}"' for w in words),)).fetchall()
    finally:
        index.close()
    return {rowid: rank for rank, (rowid,) in enumerate(hits, start=1)}


def nearest(conn, blob: bytes, k: int, where: str, params: list, query: str = "") -> list:
    # Filter first, then rank: a vec0 KNN query would apply k before the filter.
    rows = conn.execute(
        f"""SELECT d.id, d.source, d.category, d.content, vec_distance_L2(v.embedding, ?) AS dist
            FROM documents d JOIN vec_items v ON v.rowid = d.id
            {where} ORDER BY dist""",
        (blob, *params),
    ).fetchall()
    words = _word_ranks(rows, query)
    if words:
        # Reciprocal rank fusion of the vector order and the word order.
        score = {r[0]: 1 / (60 + i) + (1 / (60 + words[r[0]]) if r[0] in words else 0)
                 for i, r in enumerate(rows, start=1)}
        rows.sort(key=lambda r: -score[r[0]])
    return rows[:k]


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    conn = connect()
    if cmd == "save":
        source, category, content = sys.argv[2], sys.argv[3], sys.argv[4]
        try:
            blob = embed(content)
        except EmbedderError as exc:
            sys.exit(str(exc))
        cur = conn.execute("INSERT INTO documents(source, category, content) VALUES (?, ?, ?)", (source, category, content))
        conn.execute("INSERT INTO vec_items(rowid, embedding) VALUES (?, ?)", (cur.lastrowid, blob))
        conn.commit()
        print(f"Saved memory #{cur.lastrowid} [{category}]")
    elif cmd == "search":
        query = sys.argv[2]
        k = int(sys.argv[3]) if len(sys.argv) > 3 else 5
        category = sys.argv[4] if len(sys.argv) > 4 else None
        if not query.strip():
            sys.exit("query is empty")
        if not 1 <= k <= 50:
            sys.exit("k must be between 1 and 50")
        try:
            blob = embed(query, query=True)
        except EmbedderError as exc:
            sys.exit(str(exc))
        rows = nearest(conn, blob, k, *scope(category, None, True), query=query)
        print(json.dumps([{"id": r[0], "source": r[1], "category": r[2], "content": r[3], "distance": round(r[4], 4)} for r in rows], indent=2))
    elif cmd == "list":
        limit = int(sys.argv[2]) if len(sys.argv) > 2 else 20
        rows = conn.execute("SELECT id, source, category, content FROM documents ORDER BY id DESC LIMIT ?", (limit,)).fetchall()
        print(json.dumps([{"id": r[0], "source": r[1], "category": r[2], "content": r[3]} for r in rows], indent=2))
    elif cmd == "delete":
        mem_id = int(sys.argv[2])
        conn.execute("DELETE FROM vec_items WHERE rowid = ?", (mem_id,))
        cur = conn.execute("DELETE FROM documents WHERE id = ?", (mem_id,))
        conn.commit()
        print(f"Deleted memory #{mem_id}" if cur.rowcount else f"Memory #{mem_id} not found")
