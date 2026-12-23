import http.client
import json
import subprocess
import os
import re
import socket
import struct
import sqlite3
import sys
import urllib.error
import urllib.request
from contextlib import contextmanager
from pathlib import Path
from mcp.server.mcpserver import MCPServer
from mcp.server.mcpserver.exceptions import ToolError

APP_DIR = Path(__file__).resolve().parent
if str(APP_DIR) not in sys.path:
    sys.path.insert(0, str(APP_DIR))

import memory_cli
from web_tool import fetch_clean_page as _fetch_clean_page
from doc_tool import read_pdf as _read_pdf

mcp = MCPServer("local-ai-tools")

NEAR_DUPLICATE_DISTANCE = 0.45
START_HINT = "run ~/local-ai/bin/start-ai, then retry"
STOPWORDS = frozenset("a an and are be by can do does for from how i in is it my of on or should shouldn "
                      "t the to what when which why with".split())
# An answer that opens with "the sources do not ..." is an abstention.
ABSTAIN_RE = re.compile(r"(no[,.]\s+)?(the\s+)?(provided\s+|given\s+)?sources?\s+(do(es)?\s+not|don't|doesn't)\s", re.I)


def tool(fn):
    """Register a tool that returns plain text once, without a duplicate structured copy."""
    return mcp.tool(structured_output=False)(fn)


def _port_open(port: int) -> bool:
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.5):
            return True
    except OSError:
        return False


def _compact(value) -> str:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


@contextmanager
def _db():
    path = Path(memory_cli.DB_PATH)
    if not path.is_file():
        raise ToolError(f"memory database not found at {path}; run app/init_db.py")
    conn = None
    try:
        conn = memory_cli.connect()
        yield conn
    except sqlite3.Error as exc:
        raise ToolError(f"memory database error ({path}): {exc}") from exc
    finally:
        if conn is not None:
            conn.close()


def _embed(text: str) -> bytes:
    url = memory_cli.EMBED_URL
    try:
        return memory_cli.get_embedding(text)
    except urllib.error.HTTPError as exc:
        raise ToolError(f"embedder at {url} returned HTTP {exc.code}; it may still be loading, retry shortly") from exc
    except (OSError, http.client.HTTPException) as exc:
        raise ToolError(f"embedder offline at {url}; {START_HINT}") from exc
    except (ValueError, KeyError, IndexError, TypeError, struct.error) as exc:
        raise ToolError(f"embedder at {url} sent an unexpected response: {exc!r}") from exc


def _scope(category: str | None, source: str | None, skip_commits: bool) -> tuple[str, list]:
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


def _nearest(conn, blob: bytes, k: int, where: str, params: list, query: str = "") -> list:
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


def _record(row) -> dict:
    return {"id": row[0], "source": row[1], "category": row[2], "content": row[3]}


def _check_range(name: str, value: int, low: int, high: int) -> None:
    if not low <= value <= high:
        raise ToolError(f"{name} must be between {low} and {high}")


# --- TOOLS ---

@tool
def save_memory(content: str, source: str | None = None, category: str | None = None,
                id: int | None = None) -> str:
    """Save one short note, preference or decision to local memory, or replace an existing one by passing its id. An exact duplicate is not saved twice; close matches are reported in "similar". Not for documents (use knowledge-mapper ingest_document)."""
    content = content.strip()
    if not content:
        raise ToolError("content is empty")

    with _db() as conn:
        if id is not None:
            row = conn.execute("SELECT source, category FROM documents WHERE id = ?", (id,)).fetchone()
            if not row:
                raise ToolError(f"memory #{id} not found")
            source, category = source or row[0], category or row[1]
        source, category = source or "user", category or "general"
        if category == "all":
            raise ToolError('"all" is reserved for filtering; choose another category')

        key = " ".join(content.split())
        for other_id, other in conn.execute("SELECT id, content FROM documents"):
            if other_id != id and " ".join(other.split()) == key:
                if id is None:
                    return _compact({"status": "duplicate", "id": other_id})
                raise ToolError(f"memory #{other_id} already has this content; delete one of them instead")

        blob = _embed(content)
        similar = [
            r[0] for r in _nearest(conn, blob, 4, *_scope(None, None, True))
            if r[0] != id and r[4] <= NEAR_DUPLICATE_DISTANCE
        ][:3]

        if id is None:
            cur = conn.execute(
                "INSERT INTO documents(source, category, content) VALUES (?, ?, ?)",
                (source, category, content),
            )
            saved, status = cur.lastrowid, "saved"
        else:
            conn.execute(
                "UPDATE documents SET source = ?, category = ?, content = ? WHERE id = ?",
                (source, category, content, id),
            )
            conn.execute("DELETE FROM vec_items WHERE rowid = ?", (id,))
            saved, status = id, "updated"
        conn.execute("INSERT INTO vec_items(rowid, embedding) VALUES (?, ?)", (saved, blob))
        conn.commit()

    result = {"status": status, "id": saved, "category": category}
    if similar:
        result["similar"] = similar
    return _compact(result)


@tool
def search_memory(query: str, k: int = 5, category: str | None = None, source: str | None = None) -> str:
    """Search short saved notes, preferences and decisions by meaning and shared words (best first). Imported git commits are skipped unless category="commit" or "all". source matches by prefix, e.g. "commit:repo". For document citations use knowledge-mapper query_graph."""
    if not query.strip():
        raise ToolError("query is empty")
    _check_range("k", k, 1, 50)
    with _db() as conn:
        rows = _nearest(conn, _embed(query), k, *_scope(category, source, True), query=query)
    return _compact([{**_record(r), "distance": round(r[4], 3)} for r in rows])


@tool
def list_memories(limit: int = 20, category: str | None = None, source: str | None = None,
                  before_id: int | None = None) -> str:
    """List saved memories newest first (all categories), without the embedder. Page with before_id; source matches by prefix."""
    _check_range("limit", limit, 1, 100)
    where, params = _scope(category, source, False)
    if before_id is not None:
        where += (" AND " if where else "WHERE ") + "d.id < ?"
        params.append(before_id)
    with _db() as conn:
        rows = conn.execute(
            f"SELECT d.id, d.source, d.category, d.content FROM documents d {where} ORDER BY d.id DESC LIMIT ?",
            (*params, limit + 1),
        ).fetchall()
    more = len(rows) > limit
    rows = rows[:limit]
    return _compact({"memories": [_record(r) for r in rows],
                     "next_before_id": rows[-1][0] if more else None})


@tool
def delete_memory(memory_id: int) -> str:
    """Permanently delete one saved memory by id."""
    with _db() as conn:
        conn.execute("DELETE FROM vec_items WHERE rowid = ?", (memory_id,))
        cur = conn.execute("DELETE FROM documents WHERE id = ?", (memory_id,))
        conn.commit()
    if not cur.rowcount:
        raise ToolError(f"memory #{memory_id} not found")
    return f"Deleted memory #{memory_id}"


@tool
def fetch_clean_page(url: str, max_chars: int = 6000, offset: int = 0) -> str:
    """Fetch a public webpage as clean Markdown. The first line gives total length and the next offset; call again with that offset for more."""
    try:
        return _fetch_clean_page(url, max_chars, offset)
    except ValueError as exc:
        raise ToolError(str(exc)) from exc


@tool
def read_pdf(path: str, max_chars: int = 6000, start_page: int = 1, end_page: int | None = None,
             offset: int = 0) -> str:
    """Extract text from a local PDF. The first line gives page count, length and next offset; keep start_page/end_page and pass that offset for more."""
    try:
        return _read_pdf(path, max_chars, start_page, end_page, offset)
    except ValueError as exc:
        raise ToolError(str(exc)) from exc


# --- RESOURCES ---

@mcp.resource("memory://recent")
def recent_memories_resource() -> str:
    """Latest 10 saved memories (commits excluded), each cut to 200 characters."""
    try:
        with _db() as conn:
            rows = conn.execute(
                "SELECT id, source, category, content FROM documents WHERE category != 'commit' "
                "ORDER BY id DESC LIMIT 10"
            ).fetchall()
    except ToolError as exc:
        return _compact({"error": str(exc)})
    return _compact([_record((r[0], r[1], r[2], r[3][:200])) for r in rows])


def _stack_ports() -> dict[str, int]:
    cfg_path = Path(os.environ.get("LOCAL_AI_CONFIG", "~/.config/local-ai/stack.json")).expanduser()
    ports = {"main": 8080, "router": 8081, "embedder": 8082}
    if cfg_path.exists():
        try:
            cfg = json.loads(cfg_path.read_text())
            for role in ports:
                role_cfg = cfg.get(role, {})
                if isinstance(role_cfg, dict) and "port" in role_cfg:
                    ports[role] = int(role_cfg["port"])
        except Exception:
            pass
    return ports


@mcp.resource("stack://status")
def stack_status_resource() -> str:
    """Live local AI stack port and memory DB status."""
    ports = _stack_ports()
    result = {
        role: {"port": ports[key], "open": _port_open(ports[key])}
        for role, key in (("main_lm", "main"), ("router", "router"), ("embedder", "embedder"))
    }
    try:
        with _db() as conn:
            result["saved_memories"] = conn.execute("SELECT COUNT(*) FROM documents").fetchone()[0]
    except ToolError as exc:
        result["db_error"] = str(exc)
    return _compact(result)


@mcp.prompt()
def second_opinion(question: str) -> str:
    """Answer a question and compare with Apple's on-device fm CLI."""
    return (
        f"Answer this question yourself first, then run `fm respond` via bash to get a "
        f"second opinion from Apple's on-device model and highlight any differences:\n\n{question}"
    )

def _main_model_and_port() -> tuple[str, int]:
    cfg_path = Path(os.environ.get("LOCAL_AI_CONFIG", "~/.config/local-ai/stack.json")).expanduser()
    default_model = str(APP_DIR.parent / "models/main-lm")
    if cfg_path.exists():
        try:
            cfg = json.loads(cfg_path.read_text())
            main_cfg = cfg.get("main", {})
            return main_cfg.get("model", default_model), int(main_cfg.get("port", 8080))
        except Exception:
            pass
    return default_model, 8080


@tool
def ask(question: str, k: int = 5, max_tokens: int = 512, category: str | None = None) -> str:
    """Have the local model answer from saved memories only (not knowledge-mapper documents), citing memory ids. Commits are skipped unless category="commit" or "all". If you only need the raw notes, call search_memory instead."""
    if not question.strip():
        raise ToolError("question is empty")
    _check_range("k", k, 1, 20)
    _check_range("max_tokens", max_tokens, 1, 4096)
    where, params = _scope(category, None, True)
    with _db() as conn:
        if not conn.execute(f"SELECT COUNT(*) FROM documents d {where}", params).fetchone()[0]:
            raise ToolError("no saved memories in scope; save_memory first or pass category=\"all\"")
        rows = _nearest(conn, _embed(question), k, where, params, question)

    model_id, port = _main_model_and_port()
    context = "\n\n".join(f"[#{r[0]}] ({r[1]}) {r[3]}" for r in rows)
    payload = {
        "model": model_id,
        "messages": [
            {"role": "system", "content": "Answer briefly, using only the sources. Cite the source id, like [#12], after each claim it supports. If the sources do not contain the answer, say so in one sentence without citing any source id."},
            {"role": "user", "content": f"Sources:\n{context}\n\nQuestion: {question}"},
        ],
        "max_tokens": max_tokens,
    }
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}/v1/chat/completions",
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=120) as resp:
            message = json.loads(resp.read())["choices"][0]["message"]
    except urllib.error.HTTPError as exc:
        raise ToolError(f"main model on :{port} returned HTTP {exc.code}; it may still be loading, retry shortly") from exc
    except TimeoutError as exc:
        raise ToolError(f"main model on :{port} timed out; retry or lower k/max_tokens") from exc
    except (OSError, http.client.HTTPException) as exc:
        raise ToolError(f"main model offline on :{port}; {START_HINT}. search_memory works with the embedder alone") from exc
    except (ValueError, KeyError, IndexError, TypeError) as exc:
        raise ToolError(f"main model on :{port} sent an unexpected response: {exc!r}") from exc

    answer = (message.get("content") or "").strip()
    if not answer:
        raise ToolError("main model returned no answer (its token budget may have gone to reasoning); raise max_tokens")
    if ABSTAIN_RE.match(answer):
        # shortcut: also drops citations from a partial answer that opens this way; revisit if that shows up.
        answer = re.sub(r"\s*\[#\d+(?:\s*,\s*#\d+)*\]|\s*#\d+", "", answer)
    cited = [r[0] for r in rows if re.search(rf"#{r[0]}(?!\d)", answer)]
    label, ids = ("sources", cited) if cited else ("retrieved, none cited", [r[0] for r in rows])
    return f"{answer}\n{label}: {', '.join(f'#{i}' for i in ids)}"


if __name__ == "__main__":
    mcp.run()
