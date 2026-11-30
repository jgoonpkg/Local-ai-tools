import os, sys, json, sqlite3, struct, urllib.request
from pathlib import Path
import sqlite_vec

DB_PATH = os.environ.get("LOCAL_AI_DB", str(Path.home() / "local-ai" / "vectordb" / "memory.db"))
EMBED_URL = os.environ.get("EMBED_URL", "http://localhost:8082/v1/embeddings")
EMBED_MODEL = os.environ.get("EMBED_MODEL", str(Path.home() / "local-ai" / "models" / "embedder"))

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

if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    conn = connect()
    if cmd == "save":
        source, category, content = sys.argv[2], sys.argv[3], sys.argv[4]
        blob = get_embedding(content)
        cur = conn.execute("INSERT INTO documents(source, category, content) VALUES (?, ?, ?)", (source, category, content))
        conn.execute("INSERT INTO vec_items(rowid, embedding) VALUES (?, ?)", (cur.lastrowid, blob))
        conn.commit()
        print(f"Saved memory #{cur.lastrowid} [{category}]")
    elif cmd == "search":
        query = sys.argv[2]
        k = int(sys.argv[3]) if len(sys.argv) > 3 else 5
        blob = get_embedding(query)
        rows = conn.execute("""
            SELECT d.id, d.source, d.category, d.content, v.distance
            FROM vec_items v
            JOIN documents d ON d.id = v.rowid
            WHERE v.embedding MATCH ? AND k = ?
            ORDER BY v.distance
        """, (blob, k)).fetchall()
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
