#!/usr/bin/env python3
from __future__ import annotations

import asyncio
import platform
import sys
from pathlib import Path

from textual.app import App, ComposeResult
from textual.binding import Binding
from textual.containers import Horizontal, Vertical
from textual.widgets import Button, Footer, Header, Static, TextArea

sys.path.insert(0, str(Path(__file__).resolve().parent))
import stack_cli


class LocalAITUI(App):
    CSS = """
    Horizontal { height: 1fr; }
    #left { width: 42; padding: 1; border: round $accent; }
    #right { width: 1fr; padding: 1; border: round $primary; }
    .title { text-style: bold; margin-bottom: 1; }
    .status { margin-bottom: 1; }
    Button { width: 100%; margin-bottom: 1; }
    #log_view { height: 1fr; }
    """

    BINDINGS = [
        Binding("1", "toggle_slot(0)", "Toggle Main"),
        Binding("2", "toggle_slot(1)", "Toggle Router"),
        Binding("3", "toggle_slot(2)", "Toggle Embedder"),
        Binding("s", "start_all", "Start All"),
        Binding("x", "stop_all", "Stop All"),
        Binding("l", "toggle_lan", "LAN"),
        Binding("t", "cycle_log", "Next Log"),
        Binding("q", "quit", "Quit TUI"),
    ]

    def __init__(self, config_path: Path = stack_cli.DEFAULT_CONFIG_PATH):
        super().__init__()
        self.config_path = config_path
        self.cfg = stack_cli.load_config(config_path)
        self.logs_dir = Path(self.cfg["logs_dir"]).expanduser()
        self.log_tabs = ["server", "router", "embedder"]
        self.log_idx = 0
        self.last_states = {"server": "down", "router": "down", "embedder": "down"}

    def compose(self) -> ComposeResult:
        yield Header(show_clock=True)
        with Horizontal():
            with Vertical(id="left"):
                yield Static("Local AI Stack", classes="title")
                yield Static("Backend: detecting...", id="meta", classes="status")
                yield Static("1. Main (:8080): ...", id="st_server", classes="status")
                yield Static("2. Router (:8081): ...", id="st_router", classes="status")
                yield Static("3. Embedder (:8082): ...", id="st_embedder", classes="status")
                yield Static("", id="ram", classes="status")
                yield Button("Start All (s)", id="btn_start", variant="success")
                yield Button("Stop All (x)", id="btn_stop", variant="error")
                yield Button("Toggle LAN (l)", id="btn_lan")
                yield Button("Cycle Log (t)", id="btn_log")
                yield Static("", id="msg")
            with Vertical(id="right"):
                yield Static("Log: server.log", id="log_title", classes="title")
                yield TextArea("", id="log_view", read_only=True)
        yield Footer()

    async def on_mount(self) -> None:
        await self.refresh_all()
        self.set_interval(2.0, self.refresh_all)

    async def refresh_all(self) -> None:
        os_name, arch = platform.system(), platform.machine()
        _, specs = stack_cli.plan_processes(os_name, arch, self.cfg)
        ports = {s.name: s.port for s in specs}

        def poll():
            states = {name: stack_cli.check_health(p, timeout=1.0) for name, p in ports.items()}
            ram = stack_cli.read_ram_summary()
            log_name = self.log_tabs[self.log_idx]
            log_text = stack_cli.tail_log(self.logs_dir / f"{log_name}.log", 60)
            return states, ram, log_name, log_text

        states, ram, log_name, log_text = await asyncio.to_thread(poll)
        self.last_states.update(states)

        lan = "0.0.0.0" if self.cfg.get("allow_lan") else "127.0.0.1"
        backend = stack_cli.resolve_backend(os_name, arch, self.cfg.get("backend", "auto"))
        self.query_one("#meta", Static).update(f"Backend: {backend} | Host: {lan}")
        for idx, (name, label) in enumerate([("server", "Main"), ("router", "Router"), ("embedder", "Embedder")], 1):
            p = self.cfg[{"server": "main", "router": "router", "embedder": "embedder"}[name]]["port"]
            self.query_one(f"#st_{name}", Static).update(f"{idx}. {label} (:{p}): {states.get(name, 'off')}")
        self.query_one("#ram", Static).update(ram)
        self.query_one("#log_title", Static).update(f"Log: {log_name}.log")
        tv = self.query_one("#log_view", TextArea)
        if tv.text != log_text:
            tv.load_text(log_text)

    async def action_start_all(self) -> None:
        _, specs = stack_cli.plan_processes(platform.system(), platform.machine(), self.cfg)
        res = await asyncio.to_thread(lambda: [stack_cli.start_spec(s, self.logs_dir) for s in specs])
        self.query_one("#msg", Static).update(" | ".join(res))
        await self.refresh_all()

    async def action_stop_all(self) -> None:
        res = await asyncio.to_thread(lambda: [stack_cli.stop_name(n, self.logs_dir) for n in ("server", "router", "embedder")])
        self.query_one("#msg", Static).update(" | ".join(res))
        await self.refresh_all()

    async def action_toggle_slot(self, idx: int) -> None:
        name = ["server", "router", "embedder"][idx]
        _, specs = stack_cli.plan_processes(platform.system(), platform.machine(), self.cfg)
        spec = next((s for s in specs if s.name == name), None)
        if self.last_states.get(name, "down") == "down" and spec:
            msg = await asyncio.to_thread(stack_cli.start_spec, spec, self.logs_dir)
        else:
            msg = await asyncio.to_thread(stack_cli.stop_name, name, self.logs_dir)
        self.query_one("#msg", Static).update(msg)
        await self.refresh_all()

    async def action_toggle_lan(self) -> None:
        self.cfg["allow_lan"] = not self.cfg.get("allow_lan", False)
        stack_cli.save_config(self.cfg, self.config_path)
        self.query_one("#msg", Static).update(f"LAN={'ON (restart servers)' if self.cfg['allow_lan'] else 'OFF'}")
        await self.refresh_all()

    async def action_cycle_log(self) -> None:
        self.log_idx = (self.log_idx + 1) % len(self.log_tabs)
        await self.refresh_all()

    async def on_button_pressed(self, event: Button.Pressed) -> None:
        bid = event.button.id
        if bid == "btn_start":
            await self.action_start_all()
        elif bid == "btn_stop":
            await self.action_stop_all()
        elif bid == "btn_lan":
            await self.action_toggle_lan()
        elif bid == "btn_log":
            await self.action_cycle_log()


if __name__ == "__main__":
    LocalAITUI().run()
