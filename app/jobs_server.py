"""Let other apps on this Mac use the picture model that Local AI set up.

This holds no model itself. A job starts app/mlx_server.py, which is stopped after a minute without work or when
the app that asked goes away, so the memory is free between jobs.

Usage: jobs_server.py PORT images=/path/to/model
"""
import asyncio
import contextlib
import os
import socket
import sys
from collections.abc import AsyncIterator, Sequence
from pathlib import Path

import httpx
import uvicorn
from mlx_server import RejectBrowserOrigins
from starlette.applications import Starlette
from starlette.middleware import Middleware
from starlette.requests import Request
from starlette.responses import JSONResponse, Response
from starlette.routing import Route

# Only these fields are passed on: the model server also accepts file paths to write to.
IMAGE_FIELDS = ("prompt", "size", "steps", "seed")
IDLE_SECONDS = 60
START_SECONDS = 90


class EngineError(Exception):
    """Says what went wrong and what to do next."""


class Engine:
    """The model server, running only while there is work."""

    def __init__(self, command: Sequence[str], idle: float = IDLE_SECONDS) -> None:
        self.command = command
        self.idle = idle
        self.process: asyncio.subprocess.Process | None = None
        self.base = ""
        self.lock = asyncio.Lock()  # one job at a time, to protect memory
        self.timer: asyncio.Task[None] | None = None

    async def post(self, path: str, body: dict[str, object]) -> httpx.Response:
        async with self.lock:
            if self.timer:
                self.timer.cancel()
            try:
                async with httpx.AsyncClient(timeout=None, trust_env=False) as client:
                    await self._start(client)
                    reply = await client.post(self.base + path, json=body)
            except httpx.HTTPError as error:
                await self.stop()
                raise EngineError("The model stopped before it finished. It may have run out of memory. "
                                  "Close some apps and try again.") from error
            except BaseException:  # cancelled: the asking app is gone, so don't finish the job for nobody
                await self.stop()
                raise
            self.timer = asyncio.create_task(self._stop_when_idle())
            return reply

    async def _start(self, client: httpx.AsyncClient) -> None:
        if self.process and self.process.returncode is None:
            return
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        self.base = f"http://127.0.0.1:{port}"
        self.process = await asyncio.create_subprocess_exec(
            *self.command, "--host", "127.0.0.1", "--port", str(port), env={**os.environ, "HF_HUB_OFFLINE": "1"})
        for _ in range(START_SECONDS * 5):
            if self.process.returncode is not None:
                break
            with contextlib.suppress(httpx.HTTPError):
                if (await client.get(self.base + "/health", timeout=2)).status_code == 200:
                    return
            await asyncio.sleep(0.2)
        raise EngineError("The model server didn't start. Look at jobs.log in Local AI's logs.")

    async def _stop_when_idle(self) -> None:
        await asyncio.sleep(self.idle)
        async with self.lock:
            await self.stop()

    async def stop(self) -> None:
        process, self.process = self.process, None
        if process and process.returncode is None:
            process.kill()  # it only computes, so there is nothing to save
            await process.wait()


def build(models: dict[str, Path], command: Sequence[str], idle: float = IDLE_SECONDS) -> Starlette:
    engine = Engine(command, idle)

    def problem(status: int, text: str) -> Response:
        return JSONResponse({"error": {"message": text}}, status)

    async def health(_: Request) -> Response:
        return JSONResponse({"status": "healthy"})

    async def list_models(_: Request) -> Response:
        return JSONResponse({"object": "list", "data": [
            {"id": path.name, "object": "model", "kind": kind} for kind, path in models.items()]})

    async def images(request: Request) -> Response:
        try:
            body = await request.json()
        except ValueError:
            body = None
        if not isinstance(body, dict) or not isinstance(body.get("prompt"), str) or not body["prompt"].strip():
            return problem(400, "Describe the picture in a \"prompt\".")
        path = models.get("images")
        if path is None or body.get("model") != path.name:
            return problem(404, "That picture model isn't set up. Open Local AI, choose Models, then Images.")
        job = asyncio.create_task(engine.post("/v1/images/generations", {
            **{key: body[key] for key in IMAGE_FIELDS if key in body}, "model": str(path), "response_format": "b64_json"}))
        while not job.done():
            await asyncio.wait({job}, timeout=0.5)
            if not job.done() and await request.is_disconnected():
                job.cancel()
                await asyncio.wait({job})
                return Response(status_code=499)
        try:
            reply = job.result()
        except EngineError as error:
            return problem(500, str(error))
        return Response(reply.content, reply.status_code, media_type="application/json")

    @contextlib.asynccontextmanager
    async def lifespan(_: Starlette) -> AsyncIterator[None]:
        yield
        await engine.stop()

    return Starlette(lifespan=lifespan, middleware=[Middleware(RejectBrowserOrigins)], routes=[
        Route("/health", health), Route("/v1/models", list_models),
        Route("/v1/images/generations", images, methods=["POST"])])


def main() -> None:
    try:
        port = int(sys.argv[1])
        models = {kind: Path(path) for kind, path in (item.split("=", 1) for item in sys.argv[2:])}
    except (IndexError, ValueError):
        sys.exit("Usage: jobs_server.py PORT images=/path/to/model")
    command = [sys.executable, str(Path(__file__).with_name("mlx_server.py"))]
    # Without a limit, stopping waits for a running picture, and being killed for that would leave the model behind.
    uvicorn.run(build(models, command), host="127.0.0.1", port=port, timeout_graceful_shutdown=1)


if __name__ == "__main__":
    main()
