import json
import sqlite3
import struct
import sys
import sqlite_vec
from pathlib import Path

import memory_cli

DB_PATH = Path.home() / "local-ai" / "vectordb" / "memory.db"


def serialize_f32(vector: list[float]) -> bytes:
    return struct.pack(f"{len(vector)}f", *vector)


def embedding_dim() -> int:
    """Vector size of the configured embedder; 384 (bge-small) if its config can't be read."""
    try:
        return int(json.loads((Path(memory_cli.embed_model()) / "config.json").read_text())["hidden_size"])
    except (OSError, ValueError, KeyError, TypeError):
        return 384


def main():
    dim = embedding_dim()
    conn = sqlite3.connect(DB_PATH)
    conn.enable_load_extension(True)
    sqlite_vec.load(conn)
    conn.enable_load_extension(False)

    conn.execute("""
        CREATE TABLE IF NOT EXISTS documents (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            source TEXT NOT NULL,
            category TEXT NOT NULL,
            content TEXT NOT NULL
        )
    """)

    conn.execute(f"""
        CREATE VIRTUAL TABLE IF NOT EXISTS vec_items USING vec0(
            embedding float[{dim}]
        )
    """)

    dummy_vec = [0.01] * dim
    try:
        memory_cli.check_model(conn, serialize_f32(dummy_vec))  # records the embedder
    except memory_cli.ModelMismatch as exc:
        sys.exit(str(exc))

    # Test insert & vector search with a temporary dummy row, then roll back
    cur = conn.execute(
        "INSERT INTO documents (source, category, content) VALUES (?, ?, ?)",
        ("test.txt", "general", "Sample verification text"),
    )
    row_id = cur.lastrowid
    conn.execute("INSERT INTO vec_items (rowid, embedding) VALUES (?, ?)", (row_id, serialize_f32(dummy_vec)))

    hit = conn.execute(
        """
        SELECT d.source, d.category, v.distance
        FROM vec_items v
        JOIN documents d ON d.id = v.rowid
        WHERE v.embedding MATCH ? AND k = 1
    """,
        (serialize_f32(dummy_vec),),
    ).fetchone()

    conn.rollback()
    conn.close()
    print(f"Database verified at {DB_PATH} | Test query hit: {hit}")


if __name__ == "__main__":
    main()
