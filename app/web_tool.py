import re
import urllib.request
from html.parser import HTMLParser

class _TextExtractor(HTMLParser):
    def __init__(self):
        super().__init__()
        self._skip = False
        self._chunks = []

    def handle_starttag(self, tag, attrs):
        if tag in ("script", "style", "nav", "footer", "header", "noscript"):
            self._skip = True

    def handle_endtag(self, tag):
        if tag in ("script", "style", "nav", "footer", "header", "noscript"):
            self._skip = False

    def handle_data(self, data):
        if not self._skip:
            text = data.strip()
            if text:
                self._chunks.append(text)

    def get_text(self) -> str:
        raw = "\n".join(self._chunks)
        return re.sub(r"\n{3,}", "\n\n", raw)

def fetch_clean_page(url: str, max_chars: int = 6000) -> str:
    req = urllib.request.Request(
        url,
        headers={"User-Agent": "LocalAI-ResearchTool/1.0"}
    )
    with urllib.request.urlopen(req, timeout=10) as resp:
        html = resp.read().decode("utf-8", errors="ignore")
    parser = _TextExtractor()
    parser.feed(html)
    clean = parser.get_text()
    if len(clean) > max_chars:
        return clean[:max_chars] + "\n...[truncated for context limit]"
    return clean

if __name__ == "__main__":
    print(fetch_clean_page("https://example.com"))
