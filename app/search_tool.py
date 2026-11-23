import json
import sys
from ddgs import DDGS

def search_web(query: str, max_results: int = 5) -> str:
    results = DDGS().text(query, max_results=max_results)
    cleaned = [
        {
            "title": r.get("title", ""),
            "url": r.get("href", ""),
            "snippet": r.get("body", ""),
        }
        for r in (results or [])
    ]
    return json.dumps(cleaned, indent=2)

if __name__ == "__main__":
    q = sys.argv[1] if len(sys.argv) > 1 else "vildhjarta store"
    k = int(sys.argv[2]) if len(sys.argv) > 2 else 5
    print(search_web(q, k))
