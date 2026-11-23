import trafilatura

def fetch_clean_page(url: str, max_chars: int = 6000) -> str:
    downloaded = trafilatura.fetch_url(url)
    if not downloaded:
        return f"Error: Could not fetch {url}"

    clean = trafilatura.extract(
        downloaded,
        output_format="markdown",
        include_comments=False,
    )
    if not clean:
        clean = trafilatura.html2txt(downloaded) or ""

    clean = clean.strip()
    if not clean:
        return f"Error: No readable text found at {url}"

    if len(clean) > max_chars:
        return clean[:max_chars] + "\n...[truncated for context limit]"
    return clean

if __name__ == "__main__":
    print(fetch_clean_page("https://example.com"))
