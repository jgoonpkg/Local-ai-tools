# Local AI Stack (MCP Tools)

A lightweight, zero-Docker local AI toolkit and MCP server (`local-ai-tools`) for macOS, Linux, and Windows with any OpenAI-compatible model server (MLX, Ollama, LM Studio, or `llama.cpp`).

> *Designed and built with AI assistance.*

## What's Included
- **MCP Server (`app/mcp_server.py`):** Tools for `sqlite-vec` memory (`save_memory`, `search_memory`, `list_memories`, `delete_memory`), grounded Q&A over saved notes (`ask`), a `trafilatura` Markdown fetcher (`fetch_clean_page`) and a `pypdf` PDF reader (`read_pdf`), plus MCP resources and a prompt template. There is no web search tool.
- **Safety and upkeep:** MLX servers are started through `app/mlx_server.py`, which refuses requests from web browsers. After changing the embedder, run `.venv/bin/python app/memory_cli.py reindex` to rebuild saved memories.
- **Standalone CLI Tools (`app/`):** Plain Python scripts (`memory_cli.py`, `web_tool.py`, `doc_tool.py`, `ingest_commits.py`) you can run directly or wrap in any agent harness.
- **Stack Manager (`app/stack.py`):** `start`, `stop`, `restart`, `status`, `doctor` and client-config (`opencode`) actions for the main (8080), router (8081) and embedder (8082) servers, using MLX on Apple Silicon, `llama.cpp` elsewhere, or an external server. Settings live in `~/.config/local-ai/stack.json`.
- **Helper Scripts (`bin/`):** `start-ai`, `stop-ai` and `check-ai` wrap the stack manager, and `local-ai-tui` opens a terminal UI. `ai-context` (macOS) and `clean-chats` are optional helpers for one specific coding client.
- **Picture jobs (`app/jobs_server.py`):** Lets other apps on this Mac use the picture model set up in the menu bar app, at `http://127.0.0.1:8084/v1/images/generations`. The model is loaded only while there is work.
- **Menu Bar App (`macos/`):** A macOS front end for the stack; build it with `bash macos/build_app.sh`. Its Models page shows which models fit your Mac, downloads them, and can make pictures, transcribe recordings, read text aloud and get text out of scans.

## Download the Menu Bar App
Get `LocalAI-macOS.dmg` from the [latest release](https://github.com/jgoonpkg/Local-ai-tools/releases/latest) and drag **LocalAI** into Applications (Apple Silicon, macOS 26+).

The app only controls the servers; it does not include them. Clone this repository to `~/local-ai`, follow the Quick Start below and put your models in `~/local-ai/models/` (or change the paths in the app's settings).

The app is not notarized, so macOS blocks it the first time. Open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**.

## Quick Start
1. Create a Python 3.12 virtualenv and install dependencies (`mlx-vlm` is installed only on Apple Silicon):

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
