import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import memory_cli

EXPORTS = Path(__file__).resolve().parent.parent / "exports"


def load_commits(path: Path):
    raw = path.read_text(encoding="utf-8", errors="replace")
    for record in raw.split("\x1e"):
        record = record.strip("\n")
        if not record.strip():
            continue
        parts = record.split("\x1f")
        if len(parts) < 3:
            continue
        sha, subject, body = parts[0].strip(), parts[1].strip(), parts[2].strip()
        yield sha, subject, body


def main():
    conn = memory_cli.connect()
    total = 0
    for path in sorted(EXPORTS.glob("*.commits")):
        repo = path.stem
        added = 0
        for sha, subject, body in load_commits(path):
            source = f"commit:{repo}:{sha}"
            exists = conn.execute("SELECT 1 FROM documents WHERE source = ?", (source,)).fetchone()
            if exists:
                continue
            content = f"{subject}\n\n{body}".strip()
            blob = memory_cli.get_embedding(content)
            memory_cli.check_model(conn, blob)
            cur = conn.execute(
                "INSERT INTO documents(source, category, content) VALUES (?, ?, ?)",
                (source, "commit", content),
            )
            conn.execute("INSERT INTO vec_items(rowid, embedding) VALUES (?, ?)", (cur.lastrowid, blob))
            added += 1
        conn.commit()
        print(f"{repo}: added {added}")
        total += added
    print(f"done, {total} commits added")


if __name__ == "__main__":
    main()
