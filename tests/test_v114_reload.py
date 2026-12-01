"""Zero-downtime --reload (v1.15).

The supervisor starts the replacement child on the same port (SO_REUSEPORT),
waits for it to stay up, then SIGTERMs the old generation. A client polling
through the change must not see a connection-refused gap.
"""

from __future__ import annotations

import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

import pytest

_APP = '''
import os

async def app(scope, receive, send):
    if scope["type"] == "lifespan":
        while True:
            msg = await receive()
            if msg["type"] == "lifespan.startup":
                await send({"type": "lifespan.startup.complete"})
            elif msg["type"] == "lifespan.shutdown":
                await send({"type": "lifespan.shutdown.complete"})
                return
    await receive()
    body = str(os.getpid()).encode()
    await send({"type": "http.response.start", "status": 200,
                "headers": [(b"content-length", str(len(body)).encode())]})
    await send({"type": "http.response.body", "body": body})
'''


def _free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def _get(port: int, timeout: float = 2.0) -> bytes:
    return urllib.request.urlopen(
        f"http://127.0.0.1:{port}/", timeout=timeout
    ).read()


def test_reload_has_no_connection_gap(tmp_path: Path) -> None:
    app = tmp_path / "main.py"
    app.write_text(_APP)
    port = _free_port()
    proc = subprocess.Popen(
        [
            sys.executable, "-m", "saltare",
            "--reload",
            "--reload-dir", str(tmp_path),
            "--app-dir", str(tmp_path),
            "--port", str(port),
            "main:app",
        ],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
    )
    try:
        deadline = time.monotonic() + 10.0
        first: bytes | None = None
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                err = (proc.stderr.read() if proc.stderr else b"").decode(
                    errors="replace"
                )
                pytest.fail(f"reload parent exited: {err[-800:]}")
            try:
                first = _get(port, 1.0)
                break
            except (ConnectionRefusedError, urllib.error.URLError, socket.timeout):
                time.sleep(0.05)
        assert first is not None, "server never became ready"

        app.write_text(_APP + "\n# trigger reload\n")
        seen: list[bytes] = []
        deadline = time.monotonic() + 10.0
        while time.monotonic() < deadline:
            # A refused connection here is the failure this test exists for.
            seen.append(_get(port, 2.0))
            if seen[-1] != first:
                break
            time.sleep(0.1)
        assert seen and seen[-1] != first, "reload did not change the worker pid"
        assert all(pid for pid in seen)
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
