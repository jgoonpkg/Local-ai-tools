import json
import os
import sys
import urllib.request
from pathlib import Path
from ddgs import DDGS

def _get_tavily_key() -> str:
    key = os.environ.get("TAVILY_API_KEY", "").strip()
    if key:
        return key
    key_file = Path.home() / ".config" / "opencode" / "tavily.key"
    if key_file.exists():
        return key_file.read_text(encoding="utf-8").strip()
    return ""

def _search_tavily(query: str, max_results: int, api_key: str):
    payload = json.dumps({
        "query": query,
        "max_results": max_results,
        "search_depth": "basic",
    }).encode("utf-8")
    req = urllib.request.Request(
        "https://api.tavily.com/search",
        data=payload,
        headers={
            "Content-Type": "application/json",
            "Authorization": f"Bearer {api_key}",
        },
    )
    with urllib.request.urlopen(req, timeout=15) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    return [
        {
            "title": r.get("title", ""),
            "url": r.get("url", ""),
            "snippet": r.get("content", ""),
        }
        for r in data.get("results", [])
    ]

def search_web(query: str, max_results: int = 5) -> str:
    last_err = None
    tavily_key = _get_tavily_key()
    if tavily_key:
        try:
            results = _search_tavily(query, max_results, tavily_key)
            if results:
                return json.dumps(results, indent=2)
        except Exception as e:
            last_err = f"tavily: {e}"

    for backend in ("auto", "bing", "yahoo", "brave"):
        try:
            results = DDGS().text(query, max_results=max_results, backend=backend)
            if results:
                cleaned = [
                    {
                        "title": r.get("title", ""),
                        "url": r.get("href", ""),
                        "snippet": r.get("body", ""),
                    }
                    for r in results
                ]
                return json.dumps(cleaned, indent=2)
        except Exception as e:
            last_err = str(e)

    return json.dumps({"results": [], "error": last_err or "No results found."}, indent=2)

if __name__ == "__main__":
    q = sys.argv[1] if len(sys.argv) > 1 else "vildhjarta store"
    k = int(sys.argv[2]) if len(sys.argv) > 2 else 5
    print(search_web(q, k))
