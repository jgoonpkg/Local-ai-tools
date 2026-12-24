"""Run mlx_vlm.server with browser access removed.

The library allows every origin, so any website could call the models on this Mac and read the replies,
including by naming a local image file. Command-line tools and apps send no Origin header; browsers do.
"""
from starlette.middleware.cors import CORSMiddleware


class RejectBrowserOrigins:
    """Refuse requests carrying an Origin header, before they reach a model."""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] in ("http", "websocket") and any(k == b"origin" for k, _ in scope["headers"]):
            if scope["type"] == "websocket":
                await send({"type": "websocket.close", "code": 1008})
                return
            await send({"type": "http.response.start", "status": 403,
                        "headers": [(b"content-type", b"text/plain")]})
            await send({"type": "http.response.body", "body": b"browser requests are not allowed"})
            return
        await self.app(scope, receive, send)


def lock_down(app) -> None:
    """Swap the allow-everything CORS middleware for the origin check. Call before the first request."""
    app.user_middleware = [m for m in app.user_middleware if m.cls is not CORSMiddleware]
    app.add_middleware(RejectBrowserOrigins)


def main() -> None:
    from mlx_vlm import server  # pyright: ignore[reportMissingImports]

    lock_down(server.app)
    server.main()  # uvicorn imports "mlx_vlm.server:app", which is the object changed above


if __name__ == "__main__":
    main()
