"""Request bodies larger than the read buffer must actually stream (v1.14).

The pool serves 4 KiB first and upgrades to 16 KiB, so every declared body
above 16 384 bytes engages the streaming path. Before v1.14 the connection
was left in `.writing`, readable events were routed to `doWrite` instead of
`doReadHttp`, and the rest of the body was never read: a 2 MB upload simply
hung until the client timed out. These tests pin the whole path:

  - just above the large-buffer ceiling (17 KiB)
  - a 2 MiB Content-Length body (the reported real-world case)
  - the same size with chunked Transfer-Encoding
  - a large body after a completed keep-alive request on the same socket
  - Expect: 100-continue with a large body
  - an explicit max_request_body still rejecting an oversize body with 413

All large-body cases run with the v1.14 default (`max_request_body=0`,
unlimited), so they also pin the uvicorn/daphne-compatible default.
"""

from __future__ import annotations

import platform as _platform
import socket
import threading
import time
from typing import Any

import pytest

_TIMING_FACTOR: float = 4.0 if _platform.machine() in {"aarch64", "arm64"} else 2.0

_BODY_BYTES = 2 * 1024 * 1024


async def _upload_app(scope: dict, receive, send) -> None:
    if scope["type"] == "lifespan":
        while True:
            msg = await receive()
            if msg["type"] == "lifespan.startup":
                await send({"type": "lifespan.startup.complete"})
            elif msg["type"] == "lifespan.shutdown":
                await send({"type": "lifespan.shutdown.complete"})
                return
        return

    total = 0
    while True:
        msg = await receive()
        if msg["type"] == "http.disconnect":
            return
        total += len(msg.get("body", b""))
        if not msg.get("more_body", False):
            break

    body = b"got " + str(total).encode("ascii") + b" bytes"
    await send({
        "type": "http.response.start",
        "status": 200,
        "headers": [(b"content-length", str(len(body)).encode("ascii"))],
    })
    await send({"type": "http.response.body", "body": body, "more_body": False})


def _free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def _serve_in_background(app: Any, port: int, **kwargs: int) -> None:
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


def _read_response(sock: socket.socket, deadline: float) -> tuple[int, bytes]:
    sock.settimeout(deadline)
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = sock.recv(65536)
        if not chunk:
            raise RuntimeError("server closed before response head")
        buf += chunk
    head, _, rest = buf.partition(b"\r\n\r\n")
    lines = head.split(b"\r\n")
    status = int(lines[0].decode("ascii").split(" ", 2)[1])
    headers: dict[str, str] = {}
    for line in lines[1:]:
        name, _, value = line.partition(b":")
        headers[name.decode("ascii").strip().lower()] = value.decode("ascii").strip()
    length = int(headers.get("content-length", "0"))
    while len(rest) < length:
        chunk = sock.recv(65536)
        if not chunk:
            raise RuntimeError("server closed mid-body")
        rest += chunk
    return status, rest[:length]


def _post(port: int, body: bytes, *, extra_headers: bytes = b"") -> tuple[int, bytes]:
    deadline = 10.0 * _TIMING_FACTOR
    with socket.create_connection(("127.0.0.1", port), timeout=deadline) as sock:
        sock.sendall(
            b"POST /upload HTTP/1.1\r\n"
            b"Host: x\r\n"
            b"Connection: close\r\n"
            b"Content-Length: " + str(len(body)).encode("ascii") + b"\r\n"
            + extra_headers +
            b"\r\n"
        )
        sock.sendall(body)
        return _read_response(sock, deadline)


def test_body_just_above_read_buffer_is_accepted() -> None:
    port = _free_port()
    _serve_in_background(_upload_app, port)

    status, body = _post(port, b"x" * (16 * 1024 + 1))
    assert status == 200
    assert body == b"got 16385 bytes"


def test_two_megabyte_body_is_accepted() -> None:
    port = _free_port()
    _serve_in_background(_upload_app, port)

    status, body = _post(port, b"x" * _BODY_BYTES)
    assert status == 200
    assert body == b"got " + str(_BODY_BYTES).encode("ascii") + b" bytes"


def test_two_megabyte_chunked_body_is_accepted() -> None:
    port = _free_port()
    _serve_in_background(_upload_app, port)

    deadline = 10.0 * _TIMING_FACTOR
    chunk = b"x" * (64 * 1024)
    wire = b""
    sent = 0
    while sent < _BODY_BYTES:
        part = chunk if _BODY_BYTES - sent >= len(chunk) else chunk[: _BODY_BYTES - sent]
        wire += format(len(part), "x").encode("ascii") + b"\r\n" + part + b"\r\n"
        sent += len(part)
    wire += b"0\r\n\r\n"

    with socket.create_connection(("127.0.0.1", port), timeout=deadline) as sock:
        sock.sendall(
            b"POST /upload HTTP/1.1\r\n"
            b"Host: x\r\n"
            b"Connection: close\r\n"
            b"Transfer-Encoding: chunked\r\n"
            b"\r\n" + wire
        )
        status, body = _read_response(sock, deadline)
    assert status == 200
    assert body == b"got " + str(_BODY_BYTES).encode("ascii") + b" bytes"


def test_large_body_after_keepalive_request() -> None:
    port = _free_port()
    _serve_in_background(_upload_app, port)
    deadline = 10.0 * _TIMING_FACTOR

    with socket.create_connection(("127.0.0.1", port), timeout=deadline) as sock:
        sock.sendall(b"GET / HTTP/1.1\r\nHost: x\r\nConnection: keep-alive\r\n\r\n")
        status, _ = _read_response(sock, deadline)
        assert status == 200

        body = b"x" * _BODY_BYTES
        sock.sendall(
            b"POST /upload HTTP/1.1\r\n"
            b"Host: x\r\n"
            b"Connection: close\r\n"
            b"Content-Length: " + str(len(body)).encode("ascii") + b"\r\n"
            b"\r\n"
        )
        sock.sendall(body)
        status, response = _read_response(sock, deadline)
    assert status == 200
    assert response == b"got " + str(_BODY_BYTES).encode("ascii") + b" bytes"


def test_large_body_keepalive_then_next_request() -> None:
    """Streaming a body must leave kept-alive connections reusable.

    v1.14 reset the streamed offsets when the body completes; otherwise
    `keepAliveReset` computed `leftover = read_total - (body_offset +
    body_len)` with a 2 MiB `body_len` and wrapped, corrupting the buffer.
    """
    port = _free_port()
    _serve_in_background(_upload_app, port)
    deadline = 10.0 * _TIMING_FACTOR
    body = b"x" * _BODY_BYTES

    with socket.create_connection(("127.0.0.1", port), timeout=deadline) as sock:
        sock.sendall(
            b"POST /upload HTTP/1.1\r\n"
            b"Host: x\r\n"
            b"Connection: keep-alive\r\n"
            b"Content-Length: " + str(len(body)).encode("ascii") + b"\r\n"
            b"\r\n"
        )
        sock.sendall(body)
        status, response = _read_response(sock, deadline)
        assert status == 200
        assert response == b"got " + str(_BODY_BYTES).encode("ascii") + b" bytes"

        sock.sendall(b"GET /after HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        status, response = _read_response(sock, deadline)
    assert status == 200
    assert response == b"got 0 bytes"


def test_expect_100_continue_with_large_body() -> None:
    port = _free_port()
    _serve_in_background(_upload_app, port)
    deadline = 10.0 * _TIMING_FACTOR
    body = b"x" * _BODY_BYTES

    with socket.create_connection(("127.0.0.1", port), timeout=deadline) as sock:
        sock.sendall(
            b"POST /upload HTTP/1.1\r\n"
            b"Host: x\r\n"
            b"Connection: close\r\n"
            b"Expect: 100-continue\r\n"
            b"Content-Length: " + str(len(body)).encode("ascii") + b"\r\n"
            b"\r\n"
        )
        status, _ = _read_response(sock, deadline)
        assert status == 100
        sock.sendall(body)
        status, response = _read_response(sock, deadline)
    assert status == 200
    assert response == b"got " + str(_BODY_BYTES).encode("ascii") + b" bytes"


def test_explicit_cap_still_rejects_large_body() -> None:
    port = _free_port()
    _serve_in_background(_upload_app, port, max_request_body=64 * 1024)
    deadline = 10.0 * _TIMING_FACTOR

    # The cap is checked from Content-Length before any body byte is read,
    # so deliberately do not send the 2 MiB: the server closes right after
    # the 413 and a full sendall would race the RST.
    with socket.create_connection(("127.0.0.1", port), timeout=deadline) as sock:
        sock.sendall(
            b"POST /upload HTTP/1.1\r\n"
            b"Host: x\r\n"
            b"Connection: close\r\n"
            b"Content-Length: " + str(_BODY_BYTES).encode("ascii") + b"\r\n"
            b"\r\n"
        )
        status, body = _read_response(sock, deadline)
    assert status == 413
    assert body == b""
