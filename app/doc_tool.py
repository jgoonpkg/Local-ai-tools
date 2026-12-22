import sys
from pathlib import Path

from pypdf import PdfReader

from web_tool import paginate, span_label


def read_pdf(path: str, max_chars: int = 6000, start_page: int = 1,
             end_page: int | None = None, offset: int = 0) -> str:
    p = Path(path).expanduser()
    if not p.is_file():
        raise ValueError(f"File not found: {p}")

    try:
        reader = PdfReader(str(p))
        total_pages = len(reader.pages)
    except Exception as exc:
        raise ValueError(f"Could not open {p.name} as a PDF: {exc}") from exc

    last = total_pages if end_page is None else min(total_pages, end_page)
    if start_page < 1 or start_page > total_pages:
        raise ValueError(f"start_page {start_page} is out of range; {p.name} has {total_pages} pages")
    if last < start_page:
        raise ValueError(f"end_page {end_page} is before start_page {start_page}")

    chunks = []
    for i in range(start_page - 1, last):
        try:
            text = (reader.pages[i].extract_text() or "").strip()
        except Exception as exc:
            raise ValueError(f"Could not extract page {i + 1} of {p.name}: {exc}") from exc
        if text:
            chunks.append(f"--- Page {i + 1}/{total_pages} ---\n{text}")

    out = "\n\n".join(chunks)
    if not out:
        raise ValueError(
            f"No extractable text in pages {start_page}-{last} of {p.name} "
            f"({total_pages} pages; may be scanned images)"
        )
    chunk, total, next_offset = paginate(out, max_chars, offset)
    header = f"pages {start_page}-{last} of {total_pages}; {span_label(offset, chunk, total, next_offset)}"
    return f"[{header}]\n{chunk}"


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("Usage: doc_tool.py <path.pdf> [max_chars] [start_page] [end_page] [offset]")
        sys.exit(1)
    path = sys.argv[1]
    max_chars = int(sys.argv[2]) if len(sys.argv) > 2 else 6000
    start_page = int(sys.argv[3]) if len(sys.argv) > 3 else 1
    end_page = int(sys.argv[4]) if len(sys.argv) > 4 else None
    offset = int(sys.argv[5]) if len(sys.argv) > 5 else 0
    try:
        print(read_pdf(path, max_chars, start_page, end_page, offset))
    except ValueError as exc:
        print(f"Error: {exc}")
        sys.exit(1)
