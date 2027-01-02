import json
import os
import socket
import sys
from pathlib import Path
from mcp.server.mcpserver import MCPServer
from mcp.server.mcpserver.exceptions import ToolError

APP_DIR = Path(__file__).resolve().parent
if str(APP_DIR) not in sys.path:
    sys.path.insert(0, str(APP_DIR))

from web_tool import fetch_clean_page as _fetch_clean_page
from doc_tool import read_pdf as _read_pdf

mcp = MCPServer("local-ai-tools")


def tool(fn):
    """Register a tool that returns plain text once, without a duplicate structured copy."""
    return mcp.tool(structured_output=False)(fn)


def _port_open(port: int) -> bool:
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.5):
            return True
    except OSError:
        return False


def _compact(value) -> str:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


# --- TOOLS ---


@tool
def fetch_clean_page(url: str, max_chars: int = 6000, offset: int = 0) -> str:
    """Fetch a public webpage as clean Markdown. The first line gives total length and the next offset; call again with that offset for more."""
    try:
        return _fetch_clean_page(url, max_chars, offset)
    except ValueError as exc:
        raise ToolError(str(exc)) from exc


@tool
def read_pdf(
    path: str, max_chars: int = 6000, start_page: int = 1, end_page: int | None = None, offset: int = 0
) -> str:
    """Extract text from a local PDF. The first line gives page count, length and next offset; keep start_page/end_page and pass that offset for more."""
    try:
        return _read_pdf(path, max_chars, start_page, end_page, offset)
    except ValueError as exc:
        raise ToolError(str(exc)) from exc


# --- RESOURCES ---


def _stack_ports() -> dict[str, int]:
    cfg_path = Path(os.environ.get("LOCAL_AI_CONFIG", "~/.config/local-ai/stack.json")).expanduser()
    ports = {"main": 8080, "router": 8081, "embedder": 8082}
    if cfg_path.exists():
        try:
            cfg = json.loads(cfg_path.read_text())
            for role in ports:
                role_cfg = cfg.get(role, {})
                if isinstance(role_cfg, dict) and "port" in role_cfg:
                    ports[role] = int(role_cfg["port"])
        except Exception:
            pass
    return ports


@mcp.resource("stack://status")
def stack_status_resource() -> str:
    """Live local AI stack port status."""
    ports = _stack_ports()
    return _compact(
        {
            role: {"port": ports[key], "open": _port_open(ports[key])}
            for role, key in (("main_lm", "main"), ("router", "router"), ("embedder", "embedder"))
        }
    )


if __name__ == "__main__":
    mcp.run()
