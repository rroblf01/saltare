"""uvicorn/daphne drop-in compatibility added in v1.14.

Covers the scope-level features that frameworks actually read:
  - root_path from ``saltare.run(..., root_path=...)``
  - real TCP peer in ``scope["client"]`` (not only when proxy_headers is on)
  - ASGI ``extensions`` advertisement (trailers / pathsend / early_hint)
  - RFC 7231 ``Date`` on Python-emitted responses
  - ``http.response.pathsend`` (standard spelling of saltare.sendfile)
  - ``http.response.early_hint`` (interim 103)
  - ``forwarded_allow_ips``: an untrusted peer cannot spoof X-Forwarded-For
"""

from __future__ import annotations

import json
import platform as _platform
import socket
import threading
import time

import pytest

_TIMING_FACTOR: float = 4.0 if _platform.machine() in {"aarch64", "arm64"} else 2.0


def _free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def _serve_in_background(app, port: int, **kwargs) -> None:
    from saltare import run

    threading.Thread(
        target=run,
        args=(app,),
        kwargs={"host": "127.0.0.1", "port": port, **kwargs},
        daemon=True,
    ).start()
    deadline = time.monotonic() + 2.0 * _TIMING_FACTOR
    while time.monotonic() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                return
        except (ConnectionRefusedError, socket.timeout):
            time.sleep(0.05)
    pytest.fail("server never became ready")


def _read_head(sock: socket.socket, deadline: float) -> bytes:
    sock.settimeout(deadline)
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            raise RuntimeError("server closed before response head")
        buf += chunk
    return buf


async def _scope_app(scope, receive, send):
    if scope["type"] == "lifespan":
        while True:
            msg = await receive()
            if msg["type"] == "lifespan.startup":
                await send({"type": "lifespan.startup.complete"})
            elif msg["type"] == "lifespan.shutdown":
                await send({"type": "lifespan.shutdown.complete"})
                return
        return
    await receive()
    body = json.dumps({
        "root_path": scope["root_path"],
        "client": list(scope["client"]) if scope["client"] else None,
        "extensions": sorted(scope["extensions"].keys()),
    }).encode()
    await send({
        "type": "http.response.start",
        "status": 200,
        "headers": [(b"content-type", b"application/json"),
                    (b"content-length", str(len(body)).encode())],
    })
    await send({"type": "http.response.body", "body": body})


def _get(port: int, *, headers: dict[str, str] | None = None):
    import httpx
    return httpx.get(f"http://127.0.0.1:{port}/", headers=headers or {}, timeout=5.0)


def test_root_path_and_client_and_extensions() -> None:
    port = _free_port()
    _serve_in_background(_scope_app, port, root_path="/api")

    r = _get(port)
    assert r.status_code == 200
    data = r.json()
    assert data["root_path"] == "/api"
    assert data["client"][0] == "127.0.0.1"
    assert isinstance(data["client"][1], int)
    assert "http.response.pathsend" in data["extensions"]
    assert "http.response.trailers" in data["extensions"]
    assert "http.response.early_hint" in data["extensions"]


def test_date_header_present() -> None:
    port = _free_port()
    _serve_in_background(_scope_app, port)
    r = _get(port)
    assert r.status_code == 200
    assert r.headers["date"].endswith("GMT")


def test_forwarded_allow_ips_rejects_untrusted_peer() -> None:
    port = _free_port()
    _serve_in_background(
        _scope_app, port, proxy_headers=True, forwarded_allow_ips="10.0.0.1",
    )
    r = _get(port, headers={"X-Forwarded-For": "203.0.113.99"})
    assert r.status_code == 200
    # Peer is 127.0.0.1, not in the allowlist -> header is ignored.
    assert r.json()["client"][0] == "127.0.0.1"


def test_forwarded_allow_ips_accepts_trusted_peer() -> None:
    port = _free_port()
    _serve_in_background(
        _scope_app, port, proxy_headers=True, forwarded_allow_ips="127.0.0.1",
    )
    r = _get(port, headers={"X-Forwarded-For": "203.0.113.99"})
    assert r.status_code == 200
    assert r.json()["client"] == ["203.0.113.99", 0]


async def _lifespan(receive, send) -> None:
    while True:
        msg = await receive()
        if msg["type"] == "lifespan.startup":
            await send({"type": "lifespan.startup.complete"})
        elif msg["type"] == "lifespan.shutdown":
            await send({"type": "lifespan.shutdown.complete"})
            return


async def _pathsend_app(scope, receive, send, path: str):
    if scope["type"] == "lifespan":
        await _lifespan(receive, send)
        return
    await receive()
    await send({"type": "http.response.pathsend", "path": path})


async def _early_hint_app(scope, receive, send):
    if scope["type"] == "lifespan":
        await _lifespan(receive, send)
        return
    await receive()
    await send({
        "type": "http.response.early_hint",
        "links": ["</style.css>; rel=preload; as=style"],
    })
    body = b"ok"
    await send({"type": "http.response.start", "status": 200,
                "headers": [(b"content-length", b"2")]})
    await send({"type": "http.response.body", "body": body})


def test_pathsend_extension(tmp_path) -> None:
    payload = b"pathsend works\n" * 100
    f = tmp_path / "asset.bin"
    f.write_bytes(payload)
    port = _free_port()
    _serve_in_background(
        lambda scope, receive, send: _pathsend_app(scope, receive, send, str(f)),
        port,
    )
    r = _get(port)
    assert r.status_code == 200
    assert r.content == payload


def test_early_hint_emits_103_before_final_head() -> None:
    port = _free_port()
    _serve_in_background(_early_hint_app, port)
    deadline = 5.0 * _TIMING_FACTOR
    with socket.create_connection(("127.0.0.1", port), timeout=deadline) as sock:
        sock.sendall(b"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        sock.settimeout(deadline)
        data = b""
        while True:
            chunk = sock.recv(4096)
            if not chunk:
                break
            data += chunk
    assert data.startswith(b"HTTP/1.1 103 Early Hints\r\n")
    assert b"link: </style.css>; rel=preload; as=style" in data.lower()
    assert b"HTTP/1.1 200 OK" in data


async def _ws_denial_app(scope, receive, send):
    if scope["type"] == "lifespan":
        await _lifespan(receive, send)
        return
    assert scope["type"] == "websocket"
    await receive()
    await send({
        "type": "websocket.http.response.start",
        "status": 403,
        "headers": [(b"content-type", b"text/plain")],
    })
    await send({
        "type": "websocket.http.response.body",
        "body": b"denied by app",
        "more_body": False,
    })


def test_websocket_http_response_denial() -> None:
    port = _free_port()
    _serve_in_background(_ws_denial_app, port)
    deadline = 5.0 * _TIMING_FACTOR
    with socket.create_connection(("127.0.0.1", port), timeout=deadline) as sock:
        sock.sendall(
            b"GET /ws HTTP/1.1\r\n"
            b"Host: x\r\n"
            b"Connection: Upgrade\r\n"
            b"Upgrade: websocket\r\n"
            b"Sec-WebSocket-Version: 13\r\n"
            b"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
            b"\r\n"
        )
        sock.settimeout(deadline)
        data = b""
        while b"denied by app" not in data:
            chunk = sock.recv(4096)
            if not chunk:
                break
            data += chunk
    assert data.startswith(b"HTTP/1.1 403 Forbidden\r\n")
    assert b"denied by app" in data
