"""Let other apps on this Mac use the models that Local AI set up: pictures, transcription, speech and reading.

This holds no model itself. A job starts app/mlx_server.py for its model. That process is stopped after a minute without
work, when the app that asked goes away, or when the next job needs a different model, so the memory is free between jobs.

Each model can be switched off and on while this runs: POST {"enabled": false} to /v1/models/KIND. "off" lists the
ones that start switched off.

Usage: jobs_server.py PORT [images=PATH] [transcribe=PATH] [speak=PATH] [read=PATH] [off=KIND,KIND]
"""

import asyncio
import contextlib
import logging
import os
import socket
import sys
from collections.abc import AsyncIterator, Sequence
from pathlib import Path
from typing import Any

import httpx
import uvicorn
from mlx_server import RejectBrowserOrigins
from starlette.applications import Starlette
from starlette.datastructures import UploadFile
from starlette.formparsers import MultiPartException
from starlette.middleware import Middleware
from starlette.requests import Request
from starlette.responses import JSONResponse, Response
from starlette.routing import Route

KINDS = {"images": "Images", "transcribe": "Transcribe", "speak": "Speak", "read": "Read"}
USAGE = "Usage: jobs_server.py PORT [images=PATH] [transcribe=PATH] [speak=PATH] [read=PATH] [off=KIND,KIND]"
# Only these fields are passed on: the model server also accepts file paths to write to.
IMAGE_FIELDS = ("prompt", "size", "steps", "seed")
SPEECH_VOICES = ("ryan", "aiden", "serena", "vivian")
SPEECH_INPUT_LIMIT = 1000
# The model's own settings from Jobs.swift speak(): with the server's defaults it drifts into long silences.
SPEECH_SETTINGS = {
    "response_format": "wav",
    "max_tokens": 600,
    "temperature": 0.9,
    "top_p": 1.0,
    "top_k": 50,
    "repetition_penalty": 1.05,
}
# 600 tokens is 48 seconds, far more than a part needs, so a reply this long means the model got stuck.
SPEECH_STUCK_BYTES = 47 * 48_000
READ_PROMPT = "Text Recognition:"
READ_IMAGE_PREFIXES = ("data:image/png;base64,", "data:image/jpeg;base64,")
MAX_BODY = 200 * 1024 * 1024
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
        self.kind = ""  # the kind of model the running process was started for
        self.base = ""
        self.lock = asyncio.Lock()  # one job at a time, to protect memory
        self.timer: asyncio.Task[None] | None = None

    async def run(self, kind: str, route: str, retry_over: int | None = None, **request: Any) -> httpx.Response:
        async with self.lock:
            if self.timer:
                self.timer.cancel()
            try:
                async with httpx.AsyncClient(timeout=None, trust_env=False) as client:
                    if kind != self.kind:
                        await self.stop()  # two models are never in memory together
                        self.kind = kind
                    await self._start(client)
                    reply = await client.post(self.base + route, **request)
                    if retry_over and reply.status_code == 200 and len(reply.content) > retry_over:
                        reply = await client.post(self.base + route, **request)
            except httpx.HTTPError as error:
                await self.stop()
                raise EngineError(
                    "The model stopped before it finished. It may have run out of memory. "
                    "Close some apps and try again."
                ) from error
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
            *self.command, "--host", "127.0.0.1", "--port", str(port), env={**os.environ, "HF_HUB_OFFLINE": "1"}
        )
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


class BodyLimit:
    """Reads the whole body up to a limit, so a request without a truthful Content-Length can't fill memory."""

    def __init__(self, app: Any, limit: int) -> None:
        self.app = app
        self.limit = limit

    async def __call__(self, scope: Any, receive: Any, send: Any) -> None:
        if scope["type"] != "http" or scope["method"] != "POST":
            await self.app(scope, receive, send)
            return
        chunks: list[bytes] = []
        size = 0
        while True:
            message = await receive()
            if message["type"] == "http.disconnect":
                return
            chunk = message.get("body", b"")
            size += len(chunk)
            if size > self.limit:
                await JSONResponse(
                    {
                        "error": {
                            "message": "That input is too big. Send less than 200 MB, or split it into smaller parts."
                        }
                    },
                    413,
                )(scope, receive, send)
                return
            chunks.append(chunk)
            if not message.get("more_body"):
                break
        replay = [{"type": "http.request", "body": b"".join(chunks), "more_body": False}]

        async def receive_again() -> Any:
            return replay.pop() if replay else await receive()  # after the body, disconnects still arrive

        await self.app(scope, receive_again, send)


def parse_args(argv: Sequence[str]) -> tuple[int, dict[str, Path], set[str]]:
    port = int(argv[0])
    options = dict(item.split("=", 1) for item in argv[1:])
    off = set(filter(None, options.pop("off", "").split(",")))
    if not options.keys() | off <= KINDS.keys():
        raise ValueError(USAGE)
    return port, {kind: Path(path) for kind, path in options.items()}, off


def build(
    models: dict[str, Path],
    command: Sequence[str],
    idle: float = IDLE_SECONDS,
    max_body: int = MAX_BODY,
    off: set[str] | None = None,
) -> Starlette:
    engine = Engine(command, idle)
    disabled = set(off or ())
    running: dict[asyncio.Task[httpx.Response], str] = {}  # every job, waiting ones too, and its kind

    def problem(status: int, text: str) -> Response:
        return JSONResponse({"error": {"message": text}}, status)

    def setup_check(kind: str, requested: object) -> Path | Response:
        path = models.get(kind)
        if path is None or requested != path.name:
            return problem(
                404,
                f'No {kind} model called "{requested}" is set up. Open Local AI, '
                f"choose Models, then {KINDS[kind]}, and use the folder name it shows.",
            )
        return stopped(kind) if kind in disabled else path

    def stopped(kind: str) -> Response:
        return problem(503, f"The {KINDS[kind]} model is stopped. Start it from Local AI in the menu bar.")

    async def finish(request: Request, kind: str, work: Any, media_type: str) -> Response:
        job = asyncio.create_task(work)
        running[job] = kind
        job.add_done_callback(running.pop)
        while not job.done():
            await asyncio.wait({job}, timeout=0.5)
            if not job.done() and await request.is_disconnected():
                job.cancel()
                await asyncio.wait({job})
                return Response(status_code=499)
        if job.cancelled():
            return stopped(kind)
        try:
            reply = job.result()
        except EngineError as error:
            return problem(500, str(error))
        if reply.status_code != 200:
            try:
                detail = reply.json().get("detail")
            except (ValueError, AttributeError):
                detail = None
            text = detail.rstrip(". ") if isinstance(detail, str) else "the model server did not accept the request"
            return problem(reply.status_code, f"The model reported a problem: {text}. Check the input, then try again.")
        return Response(reply.content, 200, media_type=media_type)

    async def json_body(request: Request) -> object:
        try:
            return await request.json()
        except ValueError:
            return None

    def state(kind: str) -> str:
        if kind in disabled:
            return "stopped"
        running_now = engine.process and engine.process.returncode is None  # it may have crashed since
        return "loaded" if running_now and engine.kind == kind else "ready"

    async def health(_: Request) -> Response:
        return JSONResponse({"status": "healthy", "models": {kind: state(kind) for kind in models}})

    async def switch(request: Request) -> Response:
        kind = request.path_params["kind"]
        if kind not in models:
            return problem(404, f"No {kind} model is set up.")
        body = await json_body(request)
        enabled = body.get("enabled") if isinstance(body, dict) else None
        if not isinstance(enabled, bool):
            return problem(400, 'Send {"enabled": true} or {"enabled": false}.')
        if enabled:
            disabled.discard(kind)
        else:
            disabled.add(kind)
            jobs = {job for job, its_kind in running.items() if its_kind == kind}
            for job in jobs:
                job.cancel()
            if jobs:
                await asyncio.wait(jobs)
            # While the lock is held, this model is already being stopped: by the idle timer or by another kind's job.
            if engine.kind == kind and not engine.lock.locked():
                await engine.stop()
        return JSONResponse({"state": state(kind)})

    async def list_models(_: Request) -> Response:
        return JSONResponse(
            {
                "object": "list",
                "data": [
                    {"id": path.name, "object": "model", "kind": kind}
                    for kind, path in models.items()
                    if kind not in disabled
                ],
            }
        )

    async def images(request: Request) -> Response:
        body = await json_body(request)
        if not isinstance(body, dict) or not isinstance(body.get("prompt"), str) or not body["prompt"].strip():
            return problem(400, 'Describe the picture in a "prompt".')
        path = setup_check("images", body.get("model"))
        if isinstance(path, Response):
            return path
        fields = {
            **{key: body[key] for key in IMAGE_FIELDS if key in body},
            "model": str(path),
            "response_format": "b64_json",
        }
        return await finish(
            request, "images", engine.run("images", "/v1/images/generations", json=fields), "application/json"
        )

    async def transcribe(request: Request) -> Response:
        try:
            form = await request.form()
        except MultiPartException:
            return problem(
                400, 'Send the audio as multipart form data, with the model in "model" and a WAV file in "file".'
            )
        upload = form.get("file")
        if not isinstance(upload, UploadFile):
            return problem(400, 'Send a WAV file (16 kHz, mono) in a "file" field.')
        audio = await upload.read()
        await form.close()
        path = setup_check("transcribe", form.get("model"))  # after the last wait, so a stop can't slip in between
        if isinstance(path, Response):
            return path
        return await finish(
            request,
            "transcribe",
            engine.run(
                "transcribe",
                "/v1/audio/transcriptions",
                data={"model": str(path)},
                files={"file": ("audio.wav", audio, "audio/wav")},
            ),
            "application/json",
        )

    async def speech(request: Request) -> Response:
        body = await json_body(request)
        if not isinstance(body, dict):
            return problem(400, 'Send JSON with "model", "input" and "voice".')
        text, voice = body.get("input"), body.get("voice")
        if not isinstance(text, str) or not text.strip() or len(text) > SPEECH_INPUT_LIMIT:
            return problem(400, f'Send 1 to {SPEECH_INPUT_LIMIT} characters in "input". Split longer text into parts.')
        if not isinstance(voice, str) or voice.lower() not in SPEECH_VOICES:
            return problem(400, "Choose a voice: " + ", ".join(SPEECH_VOICES) + ".")
        path = setup_check("speak", body.get("model"))
        if isinstance(path, Response):
            return path
        request_body = {"model": str(path), "input": text, "voice": voice.lower(), **SPEECH_SETTINGS}
        return await finish(
            request,
            "speak",
            engine.run("speak", "/v1/audio/speech", retry_over=SPEECH_STUCK_BYTES, json=request_body),
            "audio/wav",
        )

    async def read(request: Request) -> Response:
        body = await json_body(request)
        messages = body.get("messages") if isinstance(body, dict) else None
        if not isinstance(messages, list):
            return problem(400, 'Send JSON with "model" and "messages" holding one page image.')
        parts = [
            part
            for message in messages
            if isinstance(message, dict) and isinstance(message.get("content"), list)
            for part in message["content"]
            if isinstance(part, dict) and part.get("type") == "image_url"
        ]
        url = None
        if len(parts) == 1:
            image = parts[0].get("image_url")
            url = image.get("url") if isinstance(image, dict) else image
        if not isinstance(url, str) or not url.startswith(READ_IMAGE_PREFIXES):
            return problem(
                400, "Send exactly one page image, as a data:image/png;base64, or data:image/jpeg;base64, URL."
            )
        path = setup_check("read", body.get("model") if isinstance(body, dict) else None)
        if isinstance(path, Response):
            return path
        # Built here, not forwarded: the model server would open http, https and file URLs it is given.
        request_body = {
            "model": str(path),
            "stream": False,
            "max_tokens": 6000,
            "temperature": 0,
            "messages": [
                {
                    "role": "user",
                    "content": [
                        {"type": "image_url", "image_url": {"url": url}},
                        {"type": "text", "text": READ_PROMPT},
                    ],
                }
            ],
        }
        return await finish(
            request, "read", engine.run("read", "/v1/chat/completions", json=request_body), "application/json"
        )

    @contextlib.asynccontextmanager
    async def lifespan(_: Starlette) -> AsyncIterator[None]:
        yield
        await engine.stop()

    return Starlette(
        lifespan=lifespan,
        middleware=[Middleware(RejectBrowserOrigins), Middleware(BodyLimit, limit=max_body)],
        routes=[
            Route("/health", health),
            Route("/v1/models", list_models),
            Route("/v1/models/{kind}", switch, methods=["POST"]),
            Route("/v1/images/generations", images, methods=["POST"]),
            Route("/v1/audio/transcriptions", transcribe, methods=["POST"]),
            Route("/v1/audio/speech", speech, methods=["POST"]),
            Route("/v1/chat/completions", read, methods=["POST"]),
        ],
    )


def main() -> None:
    try:
        port, models, off = parse_args(sys.argv[1:])
    except (IndexError, ValueError):
        sys.exit(USAGE)
    command = [sys.executable, str(Path(__file__).with_name("mlx_server.py"))]
    # The app asks for the status every few seconds, which would bury everything else in the log.
    logging.getLogger("uvicorn.access").addFilter(lambda record: "GET /health " not in record.getMessage())
    # Without a limit, stopping waits for a running picture, and being killed for that would leave the model behind.
    uvicorn.run(build(models, command, off=off), host="127.0.0.1", port=port, timeout_graceful_shutdown=1)


if __name__ == "__main__":
    main()
