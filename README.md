# Local AI Stack (OpenCode + MCP Tools)

A lightweight, zero-Docker local AI toolkit and MCP server (`local-ai-tools`) for macOS, Linux, and Windows with any OpenAI-compatible model server (MLX, Ollama, LM Studio, or `llama.cpp`).

> *Designed and built with AI assistance.*

## What's Included
- **MCP Server (`app/mcp_server.py`):** Exposes local tools (`sqlite-vec` memory, `ddgs` web search, `trafilatura` Markdown fetcher, and `pypdf` PDF reader), plus live MCP resources and prompt templates.
- **Standalone CLI Tools (`app/`):** Plain Python scripts (`memory_cli.py`, `search_tool.py`, `web_tool.py`, `doc_tool.py`) you can run directly or wrap in any agent harness.
- **Helper Scripts (`bin/`):** Optional macOS scripts (`start-ai`, `stop-ai`, `check-ai`, `ai-context`, `clean-chats`) for running a dual-port `mlx_vlm.server` setup.

## Quick Start
1. Create a Python 3.12 virtualenv and install dependencies (drop `mlx-vlm` if you're not on Apple Silicon):

   ```bash
   uv venv .venv --python 3.12
   uv pip install --python .venv/bin/python -r requirements.txt
   ```

2. Initialize the local vector database:

   ```bash
   mkdir -p vectordb logs
   .venv/bin/python app/init_db.py
   ```

3. Set `EMBED_URL` / `EMBED_MODEL` env vars if your embedding server isn't on `http://localhost:8082/v1/embeddings`.
