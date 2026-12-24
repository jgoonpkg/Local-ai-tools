import asyncio
import os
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
        def send(self, d):
            self.send_response(200); self.end_headers(); self.wfile.write(json.dumps(d).encode())
        def do_GET(self): self.send({})
        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["content-length"])))
            if body["prompt"] == "crash": os._exit(1)
            if body["prompt"] == "slow": time.sleep(30)
            self.send({"got": body})
    http.server.HTTPServer(("127.0.0.1", int(sys.argv[-1])), H).serve_forever()
""")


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
        self.app = jobs_server.build({"images": Path("/models/flux")},
                                     [sys.executable, str(self.folder / "fake.py"), str(self.pids)], idle=0.5)
        await self.enterAsyncContext(self.app.router.lifespan_context(self.app))
        self.client = await self.enterAsyncContext(
            httpx.AsyncClient(transport=httpx.ASGITransport(self.app), base_url="http://jobs"))

    def started(self) -> list[int]:
        return [int(line) for line in self.pids.read_text().split()] if self.pids.exists() else []

    async def draw(self, prompt: object, **more: object) -> httpx.Response:
        return await self.client.post("/v1/images/generations", json={"model": "flux", "prompt": prompt, **more})

    async def test_lists_models_without_starting_one(self) -> None:
        data = (await self.client.get("/v1/models")).json()["data"]
        self.assertEqual([(m["id"], m["kind"]) for m in data], [("flux", "images")])
        self.assertEqual(self.started(), [])

    async def test_draws_reuses_then_frees_the_model(self) -> None:
        reply = await self.draw("a cat", size="64x64", output_path="/tmp/x", response_format="path")
        self.assertEqual(reply.json()["got"], {"prompt": "a cat", "size": "64x64", "model": "/models/flux",
                                               "response_format": "b64_json"})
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

    async def test_crash_is_reported_and_the_next_job_works(self) -> None:
        reply = await self.draw("crash")
        self.assertEqual(reply.status_code, 500)
        self.assertIn("try again", reply.json()["error"]["message"])
        self.assertEqual((await self.draw("a cat")).status_code, 200)

    async def test_cancelled_job_stops_the_model(self) -> None:
        engine = jobs_server.Engine([sys.executable, str(self.folder / "fake.py"), str(self.pids)])
        job = asyncio.create_task(engine.post("/v1/images/generations", {"prompt": "slow"}))
        while not self.started():
            await asyncio.sleep(0.05)
        await asyncio.sleep(0.5)
        job.cancel()
        await asyncio.wait({job})
        self.assertFalse(alive(self.started()[0]))


if __name__ == "__main__":
    unittest.main()
