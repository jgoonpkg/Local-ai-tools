import json
import subprocess
import os
import socket
import sys
import urllib.request
from pathlib import Path
from mcp.server.mcpserver import MCPServer

APP_DIR = Path(__file__).resolve().parent
if str(APP_DIR) not in sys.path:
    sys.path.insert(0, str(APP_DIR))

import memory_cli
from search_tool import search_web as _search_web
from web_tool import fetch_clean_page as _fetch_clean_page
from doc_tool import read_pdf as _read_pdf

mcp = MCPServer("local-ai-tools")

def _port_open(port: int) -> bool:
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.5):
            return True
    except OSError:
        return False

# --- TOOLS ---

@mcp.tool()
def save_memory(content: str, source: str = "user", category: str = "general") -> str:
    """Save a persistent note or decision to local sqlite-vec memory."""
    conn = memory_cli.connect()
    try:
        blob = memory_cli.get_embedding(content)
        cur = conn.execute(
            "INSERT INTO documents(source, category, content) VALUES (?, ?, ?)",
            (source, category, content),
        )
        conn.execute(
            "INSERT INTO vec_items(rowid, embedding) VALUES (?, ?)",
            (cur.lastrowid, blob),
        )
        conn.commit()
        return f"Saved memory #{cur.lastrowid} [{category}]"
    finally:
        conn.close()

@mcp.tool()
def search_memory(query: str, k: int = 5) -> str:
    """Search persistent local sqlite-vec memory semantically."""
    conn = memory_cli.connect()
    try:
        blob = memory_cli.get_embedding(query)
        rows = conn.execute("""
            SELECT d.id, d.source, d.category, d.content, v.distance
            FROM vec_items v
            JOIN documents d ON d.id = v.rowid
            WHERE v.embedding MATCH ? AND k = ?
            ORDER BY v.distance
        """, (blob, k)).fetchall()
        return json.dumps(
            [{"id": r[0], "source": r[1], "category": r[2], "content": r[3], "distance": round(r[4], 4)} for r in rows],
            indent=2,
        )
    finally:
        conn.close()

@mcp.tool()
def list_memories(limit: int = 20) -> str:
    """List recent saved memories from local sqlite-vec."""
    conn = memory_cli.connect()
    try:
        rows = conn.execute(
            "SELECT id, source, category, content FROM documents ORDER BY id DESC LIMIT ?",
            (limit,),
        ).fetchall()
        return json.dumps(
            [{"id": r[0], "source": r[1], "category": r[2], "content": r[3]} for r in rows],
            indent=2,
        )
    finally:
        conn.close()

@mcp.tool()
def delete_memory(memory_id: int) -> str:
    """Delete a saved memory from local sqlite-vec by ID."""
    conn = memory_cli.connect()
    try:
        conn.execute("DELETE FROM vec_items WHERE rowid = ?", (memory_id,))
        cur = conn.execute("DELETE FROM documents WHERE id = ?", (memory_id,))
        conn.commit()
        return f"Deleted memory #{memory_id}" if cur.rowcount else f"Memory #{memory_id} not found"
    finally:
        conn.close()

@mcp.tool()
def search_web(query: str, max_results: int = 5) -> str:
    """Search the web using Tavily with ddgs fallback."""
    return _search_web(query, max_results)

@mcp.tool()
def fetch_clean_page(url: str, max_chars: int = 6000) -> str:
    """Fetch a webpage as clean Markdown without HTML bloat."""
    return _fetch_clean_page(url, max_chars)

@mcp.tool()
def read_pdf(path: str, max_chars: int = 6000, start_page: int = 1, end_page: int | None = None) -> str:
    """Read text from a local PDF file with context-safe truncation."""
    return _read_pdf(path, max_chars, start_page, end_page)

GRAPH_PATH = Path(os.path.expanduser("~/.knowledge_mapper/graph.json"))

def _load_graph() -> dict:
    if not GRAPH_PATH.exists():
        return {"documents": {}, "nodes": [], "edges": []}
    return json.loads(GRAPH_PATH.read_text())

def _verify_attributions(attrs: list[dict], docs_bytes: dict[str, bytes]) -> list[dict]:
    out = []
    for a in attrs:
        item = dict(a)
        doc_b = docs_bytes.get(a.get("doc_id") or "")
        s, e = a.get("start"), a.get("end")
        if doc_b is not None and isinstance(s, int) and isinstance(e, int) and 0 <= s <= e <= len(doc_b):
            sliced = doc_b[s:e].decode("utf-8", errors="replace")
            item["span_verified"] = (sliced == a.get("excerpt"))
        else:
            item["span_verified"] = False
        out.append(item)
    return out

@mcp.tool()
def query_graph(question: str, max_paths: int = 3, doc_id: str | None = None) -> str:
    """Find matching graph nodes, one-hop neighbors, and edges with byte-verified source attributions."""
    graph = _load_graph()
    docs = graph.get("documents", {})
    docs_bytes = {k: (v.get("content") or "").encode("utf-8") for k, v in docs.items()}
    terms = [t.lower() for t in question.split() if len(t) > 2]

    def score(text: str) -> int:
        low = text.lower()
        return sum(1 for t in terms if t in low)

    node_by_id = {n["id"]: n for n in graph.get("nodes", [])}
    node_hits = []
    for node in graph.get("nodes", []):
        if doc_id and not any(a.get("doc_id") == doc_id for a in node.get("attributions", [])):
            continue
        text = " ".join([node["label"], *node.get("aliases", []), node.get("kind") or ""])
        s = score(text)
        if s:
            node_hits.append((s, node))
    node_hits.sort(key=lambda x: -x[0])

    top_nodes = [dict(n) for _, n in node_hits[:max_paths]]
    matched_ids = {n["id"] for n in top_nodes}

    edge_hits = []
    neighbor_ids = set()
    for e in graph.get("edges", []):
        if e["from"] in matched_ids or e["to"] in matched_ids:
            if doc_id and not any(a.get("doc_id") == doc_id for a in e.get("attributions", [])):
                continue
            ec = dict(e)
            ec["attributions"] = _verify_attributions(e.get("attributions", []), docs_bytes)
            edge_hits.append(ec)
            if e["from"] not in matched_ids:
                neighbor_ids.add(e["from"])
            if e["to"] not in matched_ids:
                neighbor_ids.add(e["to"])
        if len(edge_hits) >= max_paths * 4:
            break

    for n in top_nodes:
        n["attributions"] = _verify_attributions(n.get("attributions", []), docs_bytes)

    neighbors = []
    for nid in sorted(neighbor_ids):
        if nid in node_by_id:
            nb = dict(node_by_id[nid])
            nb["attributions"] = _verify_attributions(nb.get("attributions", [])[:2], docs_bytes)
            neighbors.append(nb)

    return json.dumps({
        "documents": [{"id": k, "title": v.get("title")} for k, v in docs.items()],
        "nodes": top_nodes,
        "one_hop_neighbors": neighbors,
        "edges": edge_hits,
    }, indent=2)


KM_BIN = Path(os.path.expanduser(os.environ.get("KNOWLEDGE_MAPPER_BIN", "~/knowledge-mapper/target/release/knowledge-mapper")))

@mcp.tool()
def ingest_document(path_or_text: str, title: str | None = None, doc_id: str | None = None) -> str:
    """Ingest a local PDF, text file, or raw prose into ~/.knowledge_mapper/graph.json."""
    if not KM_BIN.exists():
        return json.dumps({"error": f"knowledge-mapper binary not found at {KM_BIN}"})
    p = Path(os.path.expanduser(path_or_text))
    if p.exists() and p.is_file():
        resolved_title = title or p.stem
        resolved_id = doc_id or f"file-{p.name}"
        content = _read_pdf(str(p), max_chars=200000) if p.suffix.lower() == ".pdf" else p.read_text(errors="replace")
    else:
        resolved_title = title or "MCP Note"
        resolved_id = doc_id or f"note-{abs(hash(path_or_text)) % 10**8}"
        content = path_or_text
    payload = json.dumps({"doc_id": resolved_id, "title": resolved_title, "content": content})
    res = subprocess.run([str(KM_BIN), "--ingest"], input=payload, text=True, capture_output=True, timeout=60)
    if res.returncode != 0:
        return json.dumps({"error": res.stderr.strip() or f"exit {res.returncode}"})
    return res.stdout.strip()

# --- RESOURCES ---

@mcp.resource("memory://recent")
def recent_memories_resource() -> str:
    """Latest 10 memories stored in sqlite-vec."""
    return list_memories(10)

@mcp.resource("stack://status")
def stack_status_resource() -> str:
    """Live local AI stack port and memory DB status."""
    conn = memory_cli.connect()
    try:
        count = conn.execute("SELECT COUNT(*) FROM documents").fetchone()[0]
    finally:
        conn.close()
    return json.dumps({
        "main_vlm_port_8080": _port_open(8080),
        "router_port_8081": _port_open(8081),
        "embedder_port_8082": _port_open(8082),
        "saved_memories": count,
    }, indent=2)

# --- PROMPTS ---

@mcp.prompt()
def research_topic(topic: str) -> str:
    """Research a topic using search_web + fetch_clean_page and save key takeaways."""
    return (
        f"Research '{topic}' using local-ai-tools.search_web, read the best URL with "
        f"local-ai-tools.fetch_clean_page, summarize the key findings concisely, and ask "
        f"if I want to save them with local-ai-tools.save_memory."
    )

@mcp.prompt()
def second_opinion(question: str) -> str:
    """Answer a question and compare with Apple's on-device fm CLI."""
    return (
        f"Answer this question yourself first, then run `fm respond` via bash to get a "
        f"second opinion from Apple's on-device model and highlight any differences:\n\n{question}"
    )

if __name__ == "__main__":
    mcp.run()
