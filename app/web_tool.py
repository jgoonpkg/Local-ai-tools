import time
from urllib.parse import urlsplit

import trafilatura

CACHE_SECONDS = 600
CACHE_PAGES = 8
_cache: dict[str, tuple[float, str]] = {}


def paginate(text: str, max_chars: int, offset: int) -> tuple[str, int, int | None]:
    """Return (chunk, total_chars, next_offset). next_offset is None at the end."""
    total = len(text)
    if max_chars < 1:
        raise ValueError("max_chars must be at least 1")
    if offset < 0 or offset >= total:
        raise ValueError(f"offset {offset} is out of range; content has {total} chars")
    end = min(total, offset + max_chars)
    return text[offset:end], total, end if end < total else None


def span_label(offset: int, chunk: str, total: int, next_offset: int | None) -> str:
    tail = f"next offset={next_offset}" if next_offset is not None else "end"
    return f"chars {offset}-{offset + len(chunk)} of {total}; {tail}"


def _extract(url: str) -> str:
    response = trafilatura.downloads.fetch_response(url, decode=True)
    if response is None:
        raise ValueError(f"Could not fetch {url} (network, DNS or TLS failure)")
    if response.status != 200:
        raise ValueError(f"Could not fetch {url}: HTTP {response.status}")
    html = response.html or ""
    clean = trafilatura.extract(html, output_format="markdown", include_comments=False)
    if not clean:
        clean = trafilatura.html2txt(html) or ""
    clean = clean.strip()
    if not clean:
        raise ValueError(f"No readable text found at {url}")
    return clean


def fetch_clean_page(url: str, max_chars: int = 6000, offset: int = 0) -> str:
    if urlsplit(url).scheme not in ("http", "https"):
        raise ValueError("url must start with http:// or https://")

    now = time.monotonic()
    hit = _cache.get(url)
    if hit and now - hit[0] < CACHE_SECONDS:
        clean = hit[1]
    else:
        clean = _extract(url)
        _cache.pop(url, None)
        _cache[url] = (now, clean)
        while len(_cache) > CACHE_PAGES:
            _cache.pop(next(iter(_cache)))

    chunk, total, next_offset = paginate(clean, max_chars, offset)
    return f"[{span_label(offset, chunk, total, next_offset)}]\n{chunk}"


if __name__ == "__main__":
    try:
        print(fetch_clean_page("https://example.com"))
    except ValueError as exc:
        print(f"Error: {exc}")
