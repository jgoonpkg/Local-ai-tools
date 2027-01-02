#!/usr/bin/env python3
from __future__ import annotations

import argparse
import contextlib
import json
import os
import platform
import re
import shutil
import signal
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path

CONFIG_VERSION = 1
REPO_ROOT = Path(__file__).resolve().parent.parent
MLX_SERVER = str(Path(__file__).resolve().with_name("mlx_server.py"))  # mlx_vlm without browser access
DEFAULT_CONFIG_PATH = Path(os.environ.get("LOCAL_AI_CONFIG", "~/.config/local-ai/stack.json")).expanduser()
OPENCODE_DIR = Path("~/.config/opencode").expanduser()
DEFAULT_BASE = Path(os.environ.get("LOCAL_AI_HOME", str(REPO_ROOT))).expanduser()


@dataclass
class ProcessSpec:
    name: str
    port: int
    cmd: list[str]
    env: dict[str, str] = field(default_factory=dict)
    model: str = ""


def default_config() -> dict:
    return {
        "version": CONFIG_VERSION,
        "backend": "auto",  # auto | mlx | llama_cpp | external
        "allow_lan": False,
        "ctx": 24576,
        "router_ctx": 8192,
        "ngl": 99,
        "kv_bits": "4",
        "thinking_budget": "1024",
        "max_tokens": "auto",  # longest answer: auto | a number of tokens
        "apc": True,
        "full_context": False,  # let the main model read as much as it was built for
        "read_chunk": "auto",  # tokens read at a time with full_context: auto | a number of tokens
        "logs_dir": str(DEFAULT_BASE / "logs"),
        "main": {"enabled": True, "port": 8080, "model": str(DEFAULT_BASE / "models/main-lm")},
        "router": {"enabled": True, "port": 8081, "model": str(DEFAULT_BASE / "models/router")},
        "embedder": {"enabled": True, "port": 8082, "model": str(DEFAULT_BASE / "models/embedder")},
        "extra": [],  # [{"label", "model", "port"}]: user-labelled models
        "external": {"url": "http://127.0.0.1:11434/v1", "ollama_context_length": 24576},
    }


def load_config(path: Path = DEFAULT_CONFIG_PATH) -> dict:
    if not path.exists():
        return default_config()
    data = json.loads(path.read_text())
    if not isinstance(data, dict) or data.get("version") != CONFIG_VERSION:
        raise ValueError(f"Unsupported stack.json version: {data.get('version')!r} (expected {CONFIG_VERSION})")
    merged = default_config()
    merged.update(data)
    for k in ("main", "router", "embedder", "external"):
        if isinstance(data.get(k), dict):
            merged[k] = {**merged[k], **data[k]}
    return merged


def save_config(cfg: dict, path: Path = DEFAULT_CONFIG_PATH) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(cfg, indent=2) + "\n")
    os.replace(tmp, path)


def resolve_backend(os_name: str, arch: str, requested: str) -> str:
    if requested != "auto":
        return requested
    if os_name == "Darwin" and arch in ("arm64", "aarch64"):
        return "mlx"
    return "llama_cpp"


def _usable_extras(cfg: dict) -> list[dict]:
    """Extra models that name both a model and a real port; the app saves half-filled ones."""
    usable = []
    for extra in cfg.get("extra") or []:
        try:
            model, port = str(extra["model"]).strip(), int(extra["port"])
        except (KeyError, TypeError, ValueError):
            continue
        if model and 0 < port < 65536:
            usable.append({"model": model, "port": port})
    return usable


def _router_model_flag(model: str) -> str:
    """A reranker loaded with --model sits in the text slot and /v1/rerank loads a second copy."""
    return "--reranker-model" if "reranker" in Path(model).name.lower() else "--model"


def answer_limit(ctx: int, choice: object) -> int | None:
    """Longest answer in tokens, or None for the engine's own 2,048. Matches mlxMaxTokens in the Mac app."""
    if str(choice).strip() == "auto":
        quarter = ctx // 4
        return min(quarter, 8192) if quarter >= 2048 else None
    try:
        tokens = int(str(choice))
    except ValueError:
        tokens = 0
    if tokens < 1:
        raise ValueError(f'"max_tokens" in stack.json must be "auto" or a number above 0, not {choice!r}')
    return min(tokens, ctx // 2) if ctx > 1 else tokens  # leave room for the question


def main_context(cfg: dict) -> int:
    """What the main model can read at once. Matches mainContext in the Mac app."""
    ctx = int(cfg.get("ctx", 24576))
    if not cfg.get("full_context"):
        return ctx
    try:
        info = json.loads((Path(cfg["main"]["model"]).expanduser() / "config.json").read_text())
        return int((info.get("text_config") or info)["max_position_embeddings"])
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return ctx  # a Hugging Face name or another format doesn't say


def read_chunk(choice: object, memory_gb: float) -> int:
    """Tokens read at a time with full context. Matches readChunk in the Mac app."""
    if str(choice).strip() == "auto":
        # Measured at 16 GB: 2048 ran out of memory halfway, 512 read 250,000 tokens. The other steps are estimates.
        return 256 if memory_gb < 12 else 512 if memory_gb < 24 else 1024 if memory_gb < 48 else 2048
    try:
        tokens = int(str(choice))
    except ValueError:
        tokens = 0
    if tokens < 1:
        raise ValueError(f'"read_chunk" in stack.json must be "auto" or a number above 0, not {choice!r}')
    return tokens


def plan_processes(
    os_name: str,
    arch: str,
    cfg: dict,
    python_exe: str | None = None,
) -> tuple[str, list[ProcessSpec]]:
    backend = resolve_backend(os_name, arch, cfg.get("backend", "auto"))
    if backend == "external":
        return backend, []

    bind_host = "0.0.0.0" if cfg.get("allow_lan") else "127.0.0.1"
    py = python_exe or str(DEFAULT_BASE / ".venv/bin/python")
    ctx = main_context(cfg)
    r_ctx = int(cfg.get("router_ctx", 8192))
    ngl = int(cfg.get("ngl", 99))
    specs: list[ProcessSpec] = []

    def expand(p: str) -> str:
        return str(Path(p).expanduser())

    def extra_flags(role: str) -> list[str]:
        return str(cfg[role].get("extra_flags") or "").split()  # split on spaces, like the Mac app

    if backend == "mlx":
        if cfg["main"].get("enabled", True):
            cmd = [
                py,
                MLX_SERVER,
                "--host",
                bind_host,
                "--port",
                str(cfg["main"]["port"]),
                "--model",
                expand(cfg["main"]["model"]),
                "--max-kv-size",
                str(ctx),
                "--thinking-budget",
                str(cfg.get("thinking_budget", "1024")),
                "--max-num-seqs",
                "1",
            ]
            if str(cfg.get("kv_bits", "4")):  # empty keeps the KV cache unquantized (fp16)
                cmd += ["--kv-bits", str(cfg.get("kv_bits", "4"))]
            choice = cfg.get("max_tokens", "auto")
            limit = answer_limit(ctx, choice)
            # Automatic gives way to a limit the user exported; a chosen length wins.
            if limit and not (str(choice).strip() == "auto" and os.environ.get("MLX_VLM_MAX_TOKENS")):
                cmd += ["--max-tokens", str(limit)]
            # Qwen's template drops the 4-token empty think block from past turns, so save the cache before it.
            env = (
                {
                    "APC_ENABLED": "1",
                    "APC_NUM_BLOCKS": "64",
                    "APC_CHECKPOINT_GUARD_TOKENS": "4",
                    "APC_DISK_MAX_GB": "5",  # per model setup; the engine's own default is 20
                    # Half as many in-between saves as the engine's 2048: less written to disk, just as fast.
                    "APC_CHECKPOINT_INTERVAL_TOKENS": "4096",
                }
                # Its memory check refuses long texts before reading them.
                if cfg.get("apc", True) and not cfg.get("full_context")
                else {}
            )
            if cfg.get("full_context"):
                memory_gb = os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / 2**30
                cmd += ["--prefill-step-size", str(read_chunk(cfg.get("read_chunk", "auto"), memory_gb))]
                # The engine gives up after 10 minutes, and a long text can take longer to read.
                env["MLX_VLM_TOKEN_QUEUE_TIMEOUT"] = os.environ.get("MLX_VLM_TOKEN_QUEUE_TIMEOUT", "7200")
            cmd += extra_flags("main")
            specs.append(ProcessSpec("server", int(cfg["main"]["port"]), cmd, env, expand(cfg["main"]["model"])))
        if cfg["router"].get("enabled", True):
            cmd = [
                py,
                MLX_SERVER,
                "--host",
                bind_host,
                "--port",
                str(cfg["router"]["port"]),
                _router_model_flag(cfg["router"]["model"]),
                expand(cfg["router"]["model"]),
                "--max-kv-size",
                str(r_ctx),
                "--max-num-seqs",
                "1",
                *extra_flags("router"),
            ]
            specs.append(ProcessSpec("router", int(cfg["router"]["port"]), cmd, model=expand(cfg["router"]["model"])))
        if cfg["embedder"].get("enabled", True):
            cmd = [
                py,
                MLX_SERVER,
                "--host",
                bind_host,
                "--port",
                str(cfg["embedder"]["port"]),
                "--embedding-model",
                expand(cfg["embedder"]["model"]),
                *extra_flags("embedder"),
            ]
            specs.append(
                ProcessSpec("embedder", int(cfg["embedder"]["port"]), cmd, model=expand(cfg["embedder"]["model"]))
            )
        for extra in _usable_extras(cfg):
            cmd = [
                py,
                MLX_SERVER,
                "--host",
                bind_host,
                "--port",
                str(extra["port"]),
                "--model",
                expand(extra["model"]),
                "--max-num-seqs",
                "1",
            ]
            specs.append(ProcessSpec(f"extra-{int(extra['port'])}", int(extra["port"]), cmd))
        return backend, specs

    if backend == "llama_cpp":
        if cfg["main"].get("enabled", True):
            cmd = [
                "llama-server",
                "--host",
                bind_host,
                "--port",
                str(cfg["main"]["port"]),
                "-m",
                expand(cfg["main"]["model"]),
                "-c",
                str(ctx),
                "-np",
                "1",
                "-ngl",
                str(ngl),
            ]
            specs.append(ProcessSpec("server", int(cfg["main"]["port"]), cmd, model=expand(cfg["main"]["model"])))
        if cfg["router"].get("enabled", True):
            cmd = [
                "llama-server",
                "--host",
                bind_host,
                "--port",
                str(cfg["router"]["port"]),
                "-m",
                expand(cfg["router"]["model"]),
                "-c",
                str(r_ctx),
                "-np",
                "1",
                "-ngl",
                str(ngl),
            ]
            specs.append(ProcessSpec("router", int(cfg["router"]["port"]), cmd, model=expand(cfg["router"]["model"])))
        if cfg["embedder"].get("enabled", True):
            cmd = [
                "llama-server",
                "--host",
                bind_host,
                "--port",
                str(cfg["embedder"]["port"]),
                "-m",
                expand(cfg["embedder"]["model"]),
                "--embeddings",
                "-np",
                "1",
                "-ngl",
                str(ngl),
            ]
            specs.append(
                ProcessSpec("embedder", int(cfg["embedder"]["port"]), cmd, model=expand(cfg["embedder"]["model"]))
            )
        for extra in _usable_extras(cfg):
            cmd = [
                "llama-server",
                "--host",
                bind_host,
                "--port",
                str(extra["port"]),
                "-m",
                expand(extra["model"]),
                "-np",
                "1",
                "-ngl",
                str(ngl),
            ]
            specs.append(ProcessSpec(f"extra-{int(extra['port'])}", int(extra["port"]), cmd))
        return backend, specs

    raise ValueError(f"Unknown backend: {backend}")


def check_health(port: int, timeout: float = 1.0) -> str:
    """ready | loading | failed (it answers, but its model did not load) | down"""
    url = f"http://127.0.0.1:{port}/health"
    req = urllib.request.Request(url, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            if resp.status != 200:
                return "loading"
            body = resp.read()
    except urllib.error.HTTPError as e:
        return "loading" if e.code == 503 else "down"
    except Exception:
        return "down"
    try:
        info = json.loads(body)
    except ValueError:
        return "ready"
    if not isinstance(info, dict):
        return "ready"
    if info.get("preload_in_progress"):
        return "loading"
    # A failure is remembered until a restart, even if the model loaded later. Matches health() in the Mac app.
    failed = set(info.get("preload_failures") or {}) - set(info.get("loaded_models") or {})
    return "failed" if failed else "ready"


def is_port_busy(port: int) -> bool:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.settimeout(0.25)
        return s.connect_ex(("127.0.0.1", port)) == 0


def rotate_log(log_path: Path, max_bytes: int = 2_097_152) -> None:
    try:
        if log_path.exists() and log_path.stat().st_size > max_bytes:
            bak = Path(str(log_path) + ".1")
            if bak.exists():
                bak.unlink()
            log_path.replace(bak)
    except OSError:
        pass


def tail_log(log_path: Path, max_lines: int = 60) -> str:
    if not log_path.exists():
        return f"(no log at {log_path})"
    try:
        with log_path.open("rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            chunk = min(size, 32768)
            f.seek(max(0, size - chunk))
            data = f.read().decode("utf-8", errors="replace")
        return "\n".join(data.splitlines()[-max_lines:])
    except OSError as e:
        return f"(error reading log: {e})"


def read_ram_summary() -> str:
    if platform.system() == "Linux":
        try:
            info = {}
            for line in Path("/proc/meminfo").read_text().splitlines():
                k, v = line.split(":", 1)
                info[k] = int(v.strip().split()[0])
            tot = info["MemTotal"] / 1048576.0
            avail = info["MemAvailable"] / 1048576.0
            return f"RAM: {tot - avail:.1f} / {tot:.0f} GB"
        except Exception:
            return "RAM: n/a"
    try:
        tot = (
            int(subprocess.check_output(["sysctl", "-n", "hw.memsize"], text=True, timeout=1).strip()) / 1_073_741_824.0
        )
        vm = subprocess.check_output(["vm_stat"], text=True, timeout=1)
        page = 16384
        vals = {}
        for line in vm.splitlines():
            if "page size of" in line:
                page = int(line.split("page size of")[1].split("bytes")[0].strip())
            elif ":" in line:
                k, v = line.split(":", 1)
                num = v.strip().rstrip(".")
                if num.isdigit():
                    vals[k.strip()] = int(num)
        used = (
            (
                vals.get("Pages active", 0)
                + vals.get("Pages wired down", 0)
                + vals.get("Pages occupied by compressor", 0)
            )
            * page
            / 1_073_741_824.0
        )
        return f"RAM: {used:.1f} / {tot:.0f} GB"
    except Exception:
        return "RAM: n/a"


def start_spec(spec: ProcessSpec, logs_dir: Path) -> str:
    if is_port_busy(spec.port):
        return f"{spec.name}: port {spec.port} already in use (skipping)"
    logs_dir.mkdir(parents=True, exist_ok=True)
    log_path = logs_dir / f"{spec.name}.log"
    pid_path = logs_dir / f"{spec.name}.pid"
    # A server takes seconds to open its port; a second copy would replace its PID file and hide it from stop.
    # It may also be shutting down, which takes stop_name up to 3 seconds.
    deadline = time.monotonic() + 4
    while pid := live_pid(pid_path):
        if time.monotonic() > deadline or is_port_busy(spec.port):
            return f"{spec.name}: PID {pid} is already starting (skipping)"
        time.sleep(0.2)
    if spec.model.startswith("/") and not Path(spec.model).exists():  # anything else is a Hugging Face name
        return f"{spec.name}: not started, its model is missing at {spec.model}. Fix the path in stack.json or turn it off."
    rotate_log(log_path)
    env = {**os.environ, **spec.env}
    with log_path.open("ab") as lf:
        try:
            proc = subprocess.Popen(spec.cmd, stdout=lf, stderr=lf, env=env, start_new_session=True)
        except OSError as e:
            return f"{spec.name}: not started, {spec.cmd[0]} could not run ({e.strerror}). Run: stack.py doctor"
    pid_path.write_text(f"{proc.pid}\n")
    return f"{spec.name}: started PID {proc.pid} on :{spec.port}"


def start_all(specs: list[ProcessSpec], logs_dir: Path) -> list[str]:
    results: list[str] = []
    ports: dict[int, str] = {}
    for spec in specs:
        if spec.port in ports:
            results.append(f"{spec.name}: not started, port {spec.port} is also set for {ports[spec.port]}")
            continue
        ports[spec.port] = spec.name
        results.append(start_spec(spec, logs_dir))
    return results


def started_after(pid: int, when: float) -> bool:
    """True if pid belongs to a process younger than `when`, so the number was reused."""
    try:
        out = subprocess.run(["ps", "-o", "etime=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    except FileNotFoundError:
        return False  # shortcut: no `ps` (Windows) means no reuse check; add one if Windows gets used.
    if not out:
        return False
    days, _, clock = out.rpartition("-")
    seconds = int(days or 0) * 86400
    for i, part in enumerate(reversed(clock.split(":"))):
        seconds += int(part) * 60**i
    return time.time() - seconds > when + 5  # slack for whole-second rounding


def live_pid(pid_path: Path) -> int | None:
    """PID of the server that wrote this file, if it is still running."""
    try:
        pid = int(pid_path.read_text().strip())
        if pid <= 0 or started_after(pid, pid_path.stat().st_mtime):
            return None
        os.kill(pid, 0)
        return pid
    except (OSError, ValueError):
        return None


def stop_name(name: str, logs_dir: Path) -> str:
    pid_path = logs_dir / f"{name}.pid"
    if not pid_path.exists():
        return f"{name}: no PID file"

    def forget() -> None:
        # The server may have been started again while this one was shutting down.
        with contextlib.suppress(OSError):
            if pid_path.read_text().strip() == str(pid):
                pid_path.unlink()

    try:
        pid = int(pid_path.read_text().strip())
    except ValueError:
        pid_path.unlink(missing_ok=True)
        return f"{name}: invalid PID file removed"
    if pid <= 0 or started_after(pid, pid_path.stat().st_mtime):
        pid_path.unlink(missing_ok=True)
        return f"{name}: stale PID file removed (PID {pid} is not this server)"
    try:
        os.kill(pid, signal.SIGTERM)
        for _ in range(30):
            time.sleep(0.1)
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                forget()
                return f"{name}: stopped PID {pid}"
        os.kill(pid, signal.SIGKILL)
        forget()
        return f"{name}: force-killed PID {pid}"
    except ProcessLookupError:
        forget()
        return f"{name}: PID {pid} already exited"


def stop_all(logs_dir: Path) -> list[str]:
    """Stop every server that left a PID file, including ones the config no longer enables."""
    names = [p.stem for p in sorted(logs_dir.glob("*.pid"))]
    # All at once: a start meanwhile would skip a server that is still up, only for it to be stopped next.
    with ThreadPoolExecutor(max_workers=len(names) or 1) as pool:
        results = list(pool.map(lambda name: stop_name(name, logs_dir), names))
    return results or ["no running servers recorded"]


def run_doctor(cfg: dict) -> int:
    os_name, arch = platform.system(), platform.machine()
    backend = resolve_backend(os_name, arch, cfg.get("backend", "auto"))
    print(f"Platform: {os_name} {arch} | Python: {sys.executable} ({platform.machine()}) | Backend: {backend}")
    ok = True
    if os_name == "Darwin" and arch == "x86_64":
        try:
            if subprocess.check_output(["sysctl", "-n", "sysctl.proc_translated"], text=True).strip() == "1":
                print("WARN: Running x86_64 Python under Rosetta on Apple Silicon; MLX requires native arm64 Python.")
                ok = False
        except Exception:
            pass
    if backend == "llama_cpp":
        if shutil.which("llama-server"):
            print(f"llama-server: {shutil.which('llama-server')}")
        else:
            print("MISSING: llama-server not found on PATH")
            ok = False
    elif backend == "mlx":
        py = DEFAULT_BASE / ".venv/bin/python"
        print(f"venv python: {py} ({'exists' if py.exists() else 'MISSING'})")
        if not py.exists():
            ok = False
    try:
        import sqlite3

        conn = sqlite3.connect(":memory:")
        has_ext = hasattr(conn, "enable_load_extension")
        conn.close()
        print(f"sqlite3 extension loading: {'OK' if has_ext else 'UNAVAILABLE (needed by sqlite-vec)'}")
        if not has_ext:
            ok = False
    except Exception as e:
        print(f"sqlite3 check error: {e}")
        ok = False
    for role in ("main", "router", "embedder"):
        port = int(cfg[role]["port"])
        print(f"Port {port} ({role}): {check_health(port)} | busy={is_port_busy(port)}")
    if warning := opencode_context_warning(cfg):
        print(f"WARN: {warning}")
    free_gb = shutil.disk_usage(Path.home()).free / 1_073_741_824.0
    print(f"Free disk: {free_gb:.1f} GB")
    return 0 if ok else 1


def opencode_context_warning(cfg: dict, folder: Path | None = None) -> str | None:
    """Says so when OpenCode is set to a different context size than the main model runs with."""
    folder = folder or OPENCODE_DIR
    model, ctx = str(Path(cfg["main"]["model"]).expanduser()), main_context(cfg)
    for path in (folder / "opencode.jsonc", folder / "opencode.json"):
        if not path.exists():
            continue
        try:
            # shortcut: only whole-line comments are understood; use a JSONC parser if others turn up.
            data = json.loads(re.sub(r"(?m)^\s*//.*$", "", path.read_text()))
            providers = [*(data.get("provider") or {}).values(), *(data.get("providers") or {}).values()]
            limits = [p["models"][model].get("limit", {}).get("context") for p in providers if model in p["models"]]
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            return f"could not read the context size in {path}"
        for limit in limits:
            if limit != ctx:
                return f"{path} says this model reads {limit} tokens, but Local AI is set to {ctx}. Make them the same."
    return None


def build_opencode_config(cfg: dict, base_dir: Path = DEFAULT_BASE, repo_root: Path = REPO_ROOT) -> dict:
    main_port = int(cfg["main"]["port"])
    model = str(Path(cfg["main"]["model"]).expanduser())  # the server loads whatever name a request sends
    model_name = Path(model).name
    ctx = main_context(cfg)
    limit = {"context": ctx, "output": answer_limit(ctx, cfg.get("max_tokens", "auto")) or min(2048, ctx // 2)}
    py = str(base_dir / ".venv/bin/python")
    mcp_script = str(repo_root / "app/mcp_server.py")
    return {
        "$schema": "https://opencode.ai/config.json",
        "providers": {
            "local": {
                "package": "@opencode/ai/providers/openai-compatible",
                "settings": {"baseURL": f"http://127.0.0.1:{main_port}/v1"},
                "models": {model: {"name": f"{model_name} (Local)", "limit": limit}},
            }
        },
        "model": f"local/{model}",
        "mcp": {
            "local-ai-tools": {
                "type": "local",
                "command": [py, mcp_script],
                "enabled": True,
            }
        },
    }


def write_opencode_config(cfg: dict, path: Path | None = None) -> Path:
    target = path or OPENCODE_DIR / "opencode.json"
    if (other := target.with_suffix(".jsonc")).exists():
        raise ValueError(
            f"{other} already exists, and OpenCode would read both. "
            "Run this again with --dry-run and copy what you need into it."
        )
    target.parent.mkdir(parents=True, exist_ok=True)
    existing: dict = {}
    if target.exists() and (text := target.read_text()).strip():
        # Never replace a file we can't read: that would drop the user's own settings.
        existing = json.loads(text)
        if not isinstance(existing, dict):
            raise ValueError("top level is not a JSON object")
    generated = build_opencode_config(cfg)
    existing["$schema"] = generated["$schema"]
    existing["providers"] = {**existing.get("providers", {}), **generated["providers"]}
    existing["model"] = generated["model"]
    existing["mcp"] = {**existing.get("mcp", {}), **generated["mcp"]}
    tmp = target.with_suffix(".tmp")
    tmp.write_text(json.dumps(existing, indent=2) + "\n")
    if target.exists():
        shutil.copymode(target, tmp)  # it may hold API keys, so a private file stays private
    os.replace(tmp, target)
    return target


def main() -> int:
    ap = argparse.ArgumentParser(description="Cross-platform Local AI stack manager")
    ap.add_argument(
        "action", choices=["start", "stop", "restart", "status", "doctor", "opencode"], nargs="?", default="status"
    )
    ap.add_argument("--dry-run", action="store_true", help="Print planned commands without launching")
    ap.add_argument("--config", type=Path, default=DEFAULT_CONFIG_PATH)
    args = ap.parse_args()

    cfg = load_config(args.config)
    logs_dir = Path(cfg["logs_dir"]).expanduser()
    if args.action == "doctor":
        return run_doctor(cfg)
    if args.action == "opencode":
        if args.dry_run:
            print(json.dumps(build_opencode_config(cfg), indent=2))
            return 0
        try:
            out = write_opencode_config(cfg)
        except ValueError as exc:
            print(f"OpenCode config left unchanged; fix it and retry: {exc}", file=sys.stderr)
            return 1
        print(f"Wrote OpenCode config with local provider + MCP to {out}")
        return 0

    backend, specs = plan_processes(platform.system(), platform.machine(), cfg)
    if args.dry_run:
        print(f"Backend: {backend}")
        if backend == "external":
            print(
                f"External URL: {cfg['external']['url']} (set OLLAMA_CONTEXT_LENGTH={cfg['external']['ollama_context_length']})"
            )
        for s in specs:
            print(f"[{s.name} :{s.port}] env={s.env} cmd={' '.join(s.cmd)}")
        return 0

    if args.action == "start":
        results = start_all(specs, logs_dir)
        print("\n".join(results))
        return int(any("not started" in r for r in results))
    elif args.action == "stop":
        print("\n".join(stop_all(logs_dir)))
    elif args.action == "restart":
        print("\n".join(stop_all(logs_dir)))
        time.sleep(1.0)
        results = start_all(specs, logs_dir)
        print("\n".join(results))
        return int(any("not started" in r for r in results))
    else:
        print(f"Backend: {backend} | {read_ram_summary()}")
        for s in specs:
            print(f"  {s.name} (:{s.port}): {check_health(s.port)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
