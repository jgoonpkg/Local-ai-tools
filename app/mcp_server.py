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

@mcp.tool()
def ask(question: str, k: int = 5, max_tokens: int = 512) -> str:
    """Answer a question using the local main model, grounded in memory search results."""
    conn = memory_cli.connect()
    try:
        blob = memory_cli.get_embedding(question)
        rows = conn.execute("""
            SELECT d.source, d.content
            FROM vec_items v
            JOIN documents d ON d.id = v.rowid
            WHERE v.embedding MATCH ? AND k = ?
            ORDER BY v.distance
        """, (blob, k)).fetchall()
    finally:
        conn.close()

    context = "\n\n".join(f"[{i+1}] ({src}) {content}" for i, (src, content) in enumerate(rows))
    payload = {
        "model": str(Path.home() / "local-ai/models/main-vlm"),
        "messages": [
            {"role": "system", "content": "Write a complete answer in full sentences, using only the numbered sources. Add the citation [n] after each claim it supports. If the sources do not contain the answer, say so in a sentence."},
            {"role": "user", "content": f"Sources:\n{context}\n\nQuestion: {question}"},
        ],
        "max_tokens": max(max_tokens, 300),
    }
    req = urllib.request.Request(
        "http://127.0.0.1:8080/v1/chat/completions",
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=120) as resp:
        body = json.loads(resp.read())
    return body["choices"][0]["message"]["content"]

if __name__ == "__main__":
    mcp.run()
