import sqlite3
import struct
import sqlite_vec
from pathlib import Path

DB_PATH = Path.home() / "local-ai" / "vectordb" / "memory.db"

def serialize_f32(vector: list[float]) -> bytes:
    return struct.pack(f"{len(vector)}f", *vector)

def main():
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

    conn.execute("""
        CREATE VIRTUAL TABLE IF NOT EXISTS vec_items USING vec0(
            embedding float[384]
        )
    """)

    # Test insert & vector search with a temporary dummy row, then roll back
    dummy_vec = [0.01] * 384
    cur = conn.execute(
        "INSERT INTO documents (source, category, content) VALUES (?, ?, ?)",
        ("test.txt", "general", "Sample verification text")
    )
    row_id = cur.lastrowid
    conn.execute(
        "INSERT INTO vec_items (rowid, embedding) VALUES (?, ?)",
        (row_id, serialize_f32(dummy_vec))
    )

    hit = conn.execute("""
        SELECT d.source, d.category, v.distance
        FROM vec_items v
        JOIN documents d ON d.id = v.rowid
        WHERE v.embedding MATCH ? AND k = 1
    """, (serialize_f32(dummy_vec),)).fetchone()

    conn.rollback()
    conn.close()
    print(f"Database verified at {DB_PATH} | Test query hit: {hit}")

if __name__ == "__main__":
    main()
