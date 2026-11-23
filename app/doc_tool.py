import sys
from pathlib import Path
from pypdf import PdfReader

def read_pdf(path: str, max_chars: int = 6000, start_page: int = 1, end_page: int | None = None) -> str:
    p = Path(path).expanduser()
    if not p.exists():
        return f"Error: File not found at {p}"

    reader = PdfReader(str(p))
    total = len(reader.pages)
    start_idx = max(0, start_page - 1)
    end_idx = min(total, end_page) if end_page else total

    chunks = []
    for i in range(start_idx, end_idx):
        text = (reader.pages[i].extract_text() or "").strip()
        if text:
            chunks.append(f"--- Page {i + 1}/{total} ---\n{text}")

    out = "\n\n".join(chunks).strip()
    if not out:
        return f"Error: No extractable text in {p.name} (may be a scanned image PDF)."
    if len(out) > max_chars:
        return out[:max_chars] + "\n...[truncated for context limit]"
    return out

if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("Usage: doc_tool.py <path.pdf> [max_chars] [start_page] [end_page]")
        sys.exit(1)
    path = sys.argv[1]
    max_chars = int(sys.argv[2]) if len(sys.argv) > 2 else 6000
    start_page = int(sys.argv[3]) if len(sys.argv) > 3 else 1
    end_page = int(sys.argv[4]) if len(sys.argv) > 4 else None
    print(read_pdf(path, max_chars, start_page, end_page))
