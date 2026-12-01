"""Request-smuggling hardening added in v1.14.

Covers the framing combinations that proxies and origins disagree on:
conflicting duplicate Content-Length, TE+CL (Transfer-Encoding wins),
and malformed chunk sizes.
"""

from __future__ import annotations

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


async def _echo_len_app(scope, receive, send):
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
        total += len(msg.get("body", b""))
        if not msg.get("more_body", False):
            break
    body = str(total).encode()
    await send({"type": "http.response.start", "status": 200,
                "headers": [(b"content-length", str(len(body)).encode())]})
    await send({"type": "http.response.body", "body": body})


def _serve(port: int) -> None:
    from saltare import run

    threading.Thread(
        target=run,
        args=(_echo_len_app,),
        kwargs={"host": "127.0.0.1", "port": port},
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


def _raw(port: int, request: bytes) -> tuple[int, bytes]:
    with socket.create_connection(("127.0.0.1", port), timeout=5.0) as sock:
        try:
            sock.sendall(request)
        except (BrokenPipeError, ConnectionResetError):
            pass
        sock.settimeout(5.0)
        data = b""
        while b"\r\n\r\n" not in data:
            chunk = sock.recv(4096)
            if not chunk:
                break
            data += chunk
        if b"\r\n\r\n" not in data:
            return 0, data
        head, _, rest = data.partition(b"\r\n\r\n")
        status = int(head.split(b"\r\n", 1)[0].split(b" ", 2)[1])
        return status, rest


def test_conflicting_duplicate_content_length_is_rejected() -> None:
    port = _free_port()
    _serve(port)
    status, _ = _raw(
        port,
        b"POST / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n"
        b"Content-Length: 5\r\nContent-Length: 10\r\n\r\nhellohello",
    )
    assert status == 400


def test_identical_duplicate_content_length_is_accepted() -> None:
    port = _free_port()
    _serve(port)
    status, body = _raw(
        port,
        b"POST / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n"
        b"Content-Length: 5\r\nContent-Length: 5\r\n\r\nhello",
    )
    assert status == 200
    assert body == b"5"


def test_transfer_encoding_wins_over_content_length() -> None:
    port = _free_port()
    _serve(port)
    status, body = _raw(
        port,
        b"POST / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n"
        b"Content-Length: 999\r\nTransfer-Encoding: chunked\r\n\r\n"
        b"5\r\nhello\r\n0\r\n\r\n",
    )
    assert status == 200
    assert body == b"5"


def test_malformed_chunk_size_is_rejected() -> None:
    port = _free_port()
    _serve(port)
    status, _ = _raw(
        port,
        b"POST / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n"
        b"Transfer-Encoding: chunked\r\n\r\nZZ\r\nhello\r\n0\r\n\r\n",
    )
    assert status == 400
