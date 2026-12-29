import asyncio
import json
import os
import signal
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "app"))
try:
    import httpx
    import jobs_server
except ImportError as error:  # its libraries come with mlx-vlm, which only installs on Apple Silicon
    raise unittest.SkipTest(str(error)) from error

FAKE = textwrap.dedent("""
    import http.server, json, os, sys, time
    open(sys.argv[1], "a").write(f"{os.getpid()}\\n")
    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a): pass
        def send(self, d, status=200):
            self.send_response(status); self.end_headers(); self.wfile.write(json.dumps(d).encode())
        def do_GET(self): self.send({})
        def do_POST(self):
            raw = self.rfile.read(int(self.headers["content-length"]))
            open(sys.argv[1] + ".requests", "a").write(json.dumps([self.path, raw.decode("latin-1")]) + "\\n")
            if self.path == "/v1/audio/transcriptions": return self.send({"text": "hi"})
            body = json.loads(raw)
            if body.get("prompt") == "crash": os._exit(1)
            if body.get("prompt") == "slow": time.sleep(30)
            if body.get("input") == "reject": return self.send({"detail": "bad voice"}, 422)
            if self.path == "/v1/audio/speech":
                self.send_response(200); self.send_header("content-type", "audio/wav"); self.end_headers()
                self.wfile.write(b"x" * (47 * 48000 + 1) if body["input"] == "stuck" else b"RIFFsmall")
                return
            self.send({"got": body})
    http.server.HTTPServer(("127.0.0.1", int(sys.argv[-1])), H).serve_forever()
""")

ALL_MODELS = {
    "images": Path("/models/flux"),
    "transcribe": Path("/models/whisper"),
    "speak": Path("/models/kokoro"),
    "read": Path("/models/ocr"),
}
PNG = "data:image/png;base64,iVBORw0KGgo="


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


class JobsServerTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self) -> None:
        self.folder = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (self.folder / "fake.py").write_text(FAKE)
        self.pids = self.folder / "pids"
        self.client = await self.open({"images": Path("/models/flux")})

    async def open(self, models: dict[str, Path], max_body: int = jobs_server.MAX_BODY) -> httpx.AsyncClient:
        app = jobs_server.build(
            models, [sys.executable, str(self.folder / "fake.py"), str(self.pids)], idle=0.5, max_body=max_body
        )
        await self.enterAsyncContext(app.router.lifespan_context(app))
        return await self.enterAsyncContext(
            httpx.AsyncClient(transport=httpx.ASGITransport(app), base_url="http://jobs")
        )

    def started(self) -> list[int]:
        return [int(line) for line in self.pids.read_text().split()] if self.pids.exists() else []

    def upstream(self) -> list[tuple[str, str]]:
        log = Path(f"{self.pids}.requests")
        return [tuple(json.loads(line)) for line in log.read_text().splitlines()] if log.exists() else []

    async def draw(self, prompt: object, **more: object) -> httpx.Response:
        return await self.client.post("/v1/images/generations", json={"model": "flux", "prompt": prompt, **more})

    async def test_lists_models_without_starting_one(self) -> None:
        data = (await self.client.get("/v1/models")).json()["data"]
        self.assertEqual([(m["id"], m["kind"]) for m in data], [("flux", "images")])
        self.assertEqual(self.started(), [])

    async def test_lists_every_kind(self) -> None:
        client = await self.open(ALL_MODELS)
        data = (await client.get("/v1/models")).json()["data"]
        self.assertEqual(
            [(m["id"], m["kind"]) for m in data],
            [("flux", "images"), ("whisper", "transcribe"), ("kokoro", "speak"), ("ocr", "read")],
        )

    def test_unknown_kind_is_a_usage_error(self) -> None:
        with self.assertRaises(ValueError):
            jobs_server.parse_args(["8084", "video=/models/x"])
        self.assertEqual(
            jobs_server.parse_args(["8084", "speak=/models/x"]), (8084, {"speak": Path("/models/x")}, set())
        )
        self.assertEqual(jobs_server.parse_args(["8084", "speak=/x", "off=speak,read"])[2], {"speak", "read"})
        with self.assertRaises(ValueError):
            jobs_server.parse_args(["8084", "off=video"])

    async def test_draws_reuses_then_frees_the_model(self) -> None:
        reply = await self.draw("a cat", size="64x64", output_path="/tmp/x", response_format="path")
        self.assertEqual(
            reply.json()["got"],
            {"prompt": "a cat", "size": "64x64", "model": "/models/flux", "response_format": "b64_json"},
        )
        await self.draw("a dog")
        self.assertEqual(len(self.started()), 1)
        await asyncio.sleep(1)
        self.assertFalse(alive(self.started()[0]))
        self.assertEqual((await self.draw("again")).status_code, 200)

    async def test_bad_requests_start_nothing(self) -> None:
        self.assertEqual((await self.draw(" ")).status_code, 400)
        self.assertEqual((await self.draw(5)).status_code, 400)
        self.assertEqual((await self.client.post("/v1/images/generations", content=b"{")).status_code, 400)
        self.assertEqual((await self.draw("a cat", model="/etc")).status_code, 404)
        browser = await self.client.get("/v1/models", headers={"Origin": "https://example.com"})
        self.assertEqual(browser.status_code, 403)
        self.assertEqual(self.started(), [])

    async def test_missing_kind_says_which_tab_to_open(self) -> None:
        reply = await self.client.post("/v1/audio/speech", json={"model": "kokoro", "input": "Hi", "voice": "ryan"})
        self.assertEqual(reply.status_code, 404)
        self.assertIn("then Speak", reply.json()["error"]["message"])
        self.assertEqual(self.started(), [])

    async def test_crash_is_reported_and_the_next_job_works(self) -> None:
        reply = await self.draw("crash")
        self.assertEqual(reply.status_code, 500)
        self.assertIn("try again", reply.json()["error"]["message"])
        self.assertEqual((await self.draw("a cat")).status_code, 200)

    async def test_model_that_died_while_idle_is_not_shown_as_loaded(self) -> None:
        await self.draw("a cat")
        self.assertEqual(await self.states(self.client), {"images": "loaded"})
        os.kill(self.started()[0], signal.SIGKILL)
        await asyncio.sleep(0.2)  # well before the idle timer
        self.assertEqual(await self.states(self.client), {"images": "ready"})

    async def test_cancelled_job_stops_the_model(self) -> None:
        engine = jobs_server.Engine([sys.executable, str(self.folder / "fake.py"), str(self.pids)])
        job = asyncio.create_task(engine.run("images", "/v1/images/generations", json={"prompt": "slow"}))
        while not self.started():
            await asyncio.sleep(0.05)
        await asyncio.sleep(0.5)
        job.cancel()
        await asyncio.wait({job})
        self.assertFalse(alive(self.started()[0]))

    async def test_transcribe_sends_only_the_file_and_real_model_path(self) -> None:
        client = await self.open(ALL_MODELS)
        reply = await client.post(
            "/v1/audio/transcriptions",
            data={"model": "whisper", "language": "fr"},
            files={"file": ("mine.wav", b"RIFFaudio", "audio/wav")},
        )
        self.assertEqual(reply.json(), {"text": "hi"})
        [(path, raw)] = self.upstream()
        self.assertEqual(path, "/v1/audio/transcriptions")
        self.assertIn('name="model"\r\n\r\n/models/whisper\r\n', raw)
        self.assertIn('name="file"; filename="audio.wav"', raw)
        self.assertIn("RIFFaudio", raw)
        self.assertNotIn("language", raw)

    async def test_transcribe_without_a_file_starts_nothing(self) -> None:
        client = await self.open(ALL_MODELS)
        reply = await client.post("/v1/audio/transcriptions", data={"model": "whisper"})
        self.assertEqual(reply.status_code, 400)
        self.assertEqual(self.started(), [])

    async def test_speech_sends_the_tuned_settings(self) -> None:
        client = await self.open(ALL_MODELS)
        reply = await client.post("/v1/audio/speech", json={"model": "kokoro", "input": "Hello.", "voice": "Ryan"})
        self.assertEqual(
            (reply.status_code, reply.headers["content-type"], reply.content), (200, "audio/wav", b"RIFFsmall")
        )
        [(path, raw)] = self.upstream()
        self.assertEqual(path, "/v1/audio/speech")
        self.assertEqual(
            json.loads(raw),
            {
                "model": "/models/kokoro",
                "input": "Hello.",
                "voice": "ryan",
                "response_format": "wav",
                "max_tokens": 600,
                "temperature": 0.9,
                "top_p": 1.0,
                "top_k": 50,
                "repetition_penalty": 1.05,
            },
        )

    async def test_speech_retries_once_when_the_model_gets_stuck(self) -> None:
        client = await self.open(ALL_MODELS)
        reply = await client.post("/v1/audio/speech", json={"model": "kokoro", "input": "stuck", "voice": "vivian"})
        self.assertEqual((reply.status_code, len(reply.content)), (200, 47 * 48000 + 1))
        self.assertEqual([path for path, _ in self.upstream()], ["/v1/audio/speech", "/v1/audio/speech"])

    async def test_speech_bad_input_starts_nothing(self) -> None:
        client = await self.open(ALL_MODELS)
        bad = [
            {"input": "", "voice": "ryan"},
            {"input": "  ", "voice": "ryan"},
            {"input": "x" * 1001, "voice": "ryan"},
            {"input": 5, "voice": "ryan"},
            {"input": "Hi", "voice": "bob"},
            {"input": "Hi"},
        ]
        for body in bad:
            reply = await client.post("/v1/audio/speech", json={"model": "kokoro", **body})
            self.assertEqual(reply.status_code, 400, body)
        self.assertEqual(self.started(), [])

    async def test_upstream_error_keeps_its_status_and_says_why(self) -> None:
        client = await self.open(ALL_MODELS)
        reply = await client.post("/v1/audio/speech", json={"model": "kokoro", "input": "reject", "voice": "ryan"})
        self.assertEqual(reply.status_code, 422)
        self.assertIn("bad voice", reply.json()["error"]["message"])

    async def test_read_builds_the_upstream_request_itself(self) -> None:
        client = await self.open(ALL_MODELS)
        reply = await client.post(
            "/v1/chat/completions",
            json={
                "model": "ocr",
                "stream": True,
                "max_tokens": 99999,
                "messages": [
                    {
                        "role": "user",
                        "content": [
                            {"type": "image_url", "image_url": {"url": PNG}},
                            {"type": "text", "text": "Something else"},
                        ],
                    }
                ],
            },
        )
        expected = {
            "model": "/models/ocr",
            "stream": False,
            "max_tokens": 6000,
            "temperature": 0,
            "messages": [
                {
                    "role": "user",
                    "content": [
                        {"type": "image_url", "image_url": {"url": PNG}},
                        {"type": "text", "text": "Text Recognition:"},
                    ],
                }
            ],
        }
        self.assertEqual(reply.json(), {"got": expected})
        [(path, raw)] = self.upstream()
        self.assertEqual((path, json.loads(raw)), ("/v1/chat/completions", expected))

    async def test_read_refuses_links_paths_and_extra_images(self) -> None:
        client = await self.open(ALL_MODELS)
        refused = [
            "http://example.com/a.png",
            "https://example.com/a.png",
            "file:///etc/passwd.png",
            "/etc/passwd",
            "data:text/html;base64,PGh0bWw+",
        ]
        for url in refused:
            reply = await client.post(
                "/v1/chat/completions",
                json={
                    "model": "ocr",
                    "messages": [{"role": "user", "content": [{"type": "image_url", "image_url": {"url": url}}]}],
                },
            )
            self.assertEqual(reply.status_code, 400, url)
        two = [{"type": "image_url", "image_url": {"url": PNG}}] * 2
        reply = await client.post(
            "/v1/chat/completions", json={"model": "ocr", "messages": [{"role": "user", "content": two}]}
        )
        self.assertEqual(reply.status_code, 400)
        self.assertEqual(self.started(), [])

    async def test_switching_kinds_stops_the_old_model(self) -> None:
        client = await self.open(ALL_MODELS)
        await client.post("/v1/audio/speech", json={"model": "kokoro", "input": "Hi", "voice": "ryan"})
        first = self.started()[0]
        await client.post(
            "/v1/chat/completions",
            json={
                "model": "ocr",
                "messages": [{"role": "user", "content": [{"type": "image_url", "image_url": {"url": PNG}}]}],
            },
        )
        self.assertEqual(len(self.started()), 2)
        self.assertFalse(alive(first))
        self.assertTrue(alive(self.started()[1]))

    async def switch(self, client: httpx.AsyncClient, kind: str, enabled: object) -> httpx.Response:
        return await client.post(f"/v1/models/{kind}", json={"enabled": enabled})

    async def states(self, client: httpx.AsyncClient) -> dict[str, str]:
        return (await client.get("/health")).json()["models"]

    async def test_stopping_one_model_leaves_the_others(self) -> None:
        client = await self.open(ALL_MODELS)
        say = {"model": "kokoro", "input": "Hi", "voice": "ryan"}
        await client.post("/v1/audio/speech", json=say)
        self.assertEqual((await self.states(client))["speak"], "loaded")
        self.assertEqual((await self.switch(client, "read", False)).json(), {"state": "stopped"})
        self.assertTrue(alive(self.started()[0]))  # another kind's model stays in memory
        await self.switch(client, "speak", False)
        self.assertFalse(alive(self.started()[0]))
        reply = await client.post("/v1/audio/speech", json=say)
        self.assertEqual(reply.status_code, 503)
        self.assertIn("Speak model is stopped", reply.json()["error"]["message"])
        listed = [m["kind"] for m in (await client.get("/v1/models")).json()["data"]]
        self.assertEqual(listed, ["images", "transcribe"])
        self.assertEqual((await self.switch(client, "speak", True)).json(), {"state": "ready"})
        self.assertEqual(len(self.started()), 1)  # starting loads nothing until an app asks
        self.assertEqual((await client.post("/v1/audio/speech", json=say)).status_code, 200)

    async def test_stopping_ends_running_and_waiting_jobs_of_that_kind_only(self) -> None:
        client = await self.open(ALL_MODELS)
        slow = {"model": "flux", "prompt": "slow"}
        drawing = [asyncio.create_task(client.post("/v1/images/generations", json=slow)) for _ in range(2)]
        while not self.upstream():
            await asyncio.sleep(0.05)
        speaking = asyncio.create_task(
            client.post("/v1/audio/speech", json={"model": "kokoro", "input": "Hi", "voice": "ryan"})
        )
        await asyncio.sleep(0.1)
        await asyncio.wait_for(self.switch(client, "images", False), 5)
        self.assertEqual([(await job).status_code for job in drawing], [503, 503])
        self.assertEqual((await speaking).status_code, 200)
        self.assertFalse(alive(self.started()[0]))

    async def test_switch_refuses_bad_input_and_browsers(self) -> None:
        self.assertEqual((await self.switch(self.client, "read", False)).status_code, 404)
        self.assertEqual((await self.switch(self.client, "images", "no")).status_code, 400)
        browser = await self.client.post(
            "/v1/models/images", json={"enabled": False}, headers={"Origin": "https://example.com"}
        )
        self.assertEqual(browser.status_code, 403)
        self.assertEqual(await self.states(self.client), {"images": "ready"})

    async def test_oversize_body_is_refused_without_a_content_length(self) -> None:
        client = await self.open(ALL_MODELS, max_body=1000)

        async def chunks():
            yield b"{" + b" " * 2000

        reply = await client.post("/v1/audio/speech", content=chunks())
        self.assertEqual(reply.status_code, 413)
        self.assertIn("200 MB", reply.json()["error"]["message"])
        self.assertEqual(self.started(), [])


if __name__ == "__main__":
    unittest.main()
