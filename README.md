# Local AI Stack (MCP Tools)

A lightweight, zero-Docker local AI toolkit and MCP server (`local-ai-tools`) for macOS, Linux, and Windows with any OpenAI-compatible model server (MLX, Ollama, LM Studio, or `llama.cpp`).

## What's Included
- **MCP Server (`app/mcp_server.py`):** Tools for `sqlite-vec` memory (`save_memory`, `search_memory`, `list_memories`, `delete_memory`), a `trafilatura` Markdown fetcher (`fetch_clean_page`) and a `pypdf` PDF reader (`read_pdf`), plus MCP resources. There is no web search tool.
- **Safety and upkeep:** MLX servers are started through `app/mlx_server.py`, which refuses requests from web browsers. After changing the embedder, run `.venv/bin/python app/memory_cli.py reindex` to rebuild saved memories.
- **Standalone CLI Tools (`app/`):** Plain Python scripts (`memory_cli.py`, `web_tool.py`, `doc_tool.py`, `ingest_commits.py`) you can run directly or wrap in any agent harness.
- **Stack Manager (`app/stack.py`):** `start`, `stop`, `restart`, `status`, `doctor` and client-config (`opencode`) actions for the main (8080), router (8081) and embedder (8082) servers, using MLX on Apple Silicon, `llama.cpp` elsewhere, or an external server. Settings live in `~/.config/local-ai/stack.json`.
- **Helper Scripts (`bin/`):** `start-ai`, `stop-ai` and `check-ai` wrap the stack manager, and `local-ai-tui` opens a terminal UI. `ai-context` (macOS) and `clean-chats` are optional helpers for one specific coding client.
- **Picture jobs (`app/jobs_server.py`):** Lets other apps on this Mac use the picture, transcribe, speak and read models set up in the menu bar app, at `http://127.0.0.1:8084`: `/v1/images/generations`, `/v1/audio/transcriptions`, `/v1/audio/speech` and `/v1/chat/completions` (read only). A model is loaded only while there is work, and only one is in memory at a time. They are available whenever the app is open, and each has its own row in the menu bar to stop and start it.
- **Menu Bar App (`macos/`):** A macOS front end for the stack; build it with `bash macos/build_app.sh`. Its Models page shows which models fit your Mac, downloads them and tests that they work: chat, pictures, transcription, speech, and reading text in scans. Other apps then use them.

## Download the Menu Bar App
You need an Apple Silicon Mac (M1 or newer) with macOS 26 or newer. You don't need Terminal.

1. Get `LocalAI-macOS.dmg` from the [latest release](https://github.com/jgoonpkg/Local-ai-tools/releases/latest), open it and drag **LocalAI** into Applications.
2. Open it. macOS blocks it the first time because the app is not notarized. Go to **System Settings → Privacy & Security**, scroll down and click **Open Anyway**.
3. Click **Set Up** next to the model marked **Best for this Mac**.

The first Set Up also installs what models need to run (about 1 GB, in `~/local-ai`), using a bundled copy of [uv](https://github.com/astral-sh/uv). If it is interrupted, click **Set Up** again to continue. Afterwards the app lives in the menu bar; open it again to get its window back.

To remove everything, quit the app, then delete it and the `~/local-ai` folder. That folder also holds your models and saved notes.

## Quick Start for Developers
This sets up the MCP server, memory and command-line tools, which the app does not install. Clone this repository to `~/local-ai` before using the app, then:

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
