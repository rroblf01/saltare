"""Operational changes in v1.14: inactivity timeouts + h2 prior knowledge."""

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


def _serve(port: int, app, **kwargs) -> None:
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


async def _lifespan(receive, send) -> None:
    while True:
        msg = await receive()
        if msg["type"] == "lifespan.startup":
            await send({"type": "lifespan.startup.complete"})
        elif msg["type"] == "lifespan.shutdown":
            await send({"type": "lifespan.shutdown.complete"})
            return


async def _upload_app(scope, receive, send):
    if scope["type"] == "lifespan":
        await _lifespan(receive, send)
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


async def _scope_app(scope, receive, send):
    if scope["type"] == "lifespan":
        await _lifespan(receive, send)
        return
    await receive()
    body = scope["http_version"].encode()
    await send({"type": "http.response.start", "status": 200,
                "headers": [(b"content-length", str(len(body)).encode())]})
    await send({"type": "http.response.body", "body": body})


def test_slow_but_progressing_upload_survives_body_timeout() -> None:
    """body_timeout is now an inactivity timer, not a total deadline."""
    port = _free_port()
    _serve(port, _upload_app, body_timeout=2)

    payload = b"x" * 512
    with socket.create_connection(("127.0.0.1", port), timeout=10.0) as sock:
        sock.sendall(
            b"POST /slow HTTP/1.1\r\nHost: x\r\nConnection: close\r\n"
            b"Content-Length: " + str(len(payload) * 6).encode() + b"\r\n\r\n"
        )
        # 6 chunks x 0.5 s = 3 s total, past the 2 s body_timeout, but no
        # single gap is anywhere near it.
        for _ in range(6):
            sock.sendall(payload)
            time.sleep(0.5)
        sock.settimeout(5.0)
        data = b""
        while True:
            chunk = sock.recv(4096)
            if not chunk:
                break
            data += chunk
    assert b"HTTP/1.1 200 OK" in data
    assert str(len(payload) * 6).encode() in data.split(b"\r\n\r\n", 1)[1]


def test_h2_prior_knowledge() -> None:
    h2_conn_mod = pytest.importorskip("h2.connection")
    import h2.config
    import h2.events

    port = _free_port()
    _serve(port, _scope_app, h2_prior_knowledge=True)

    conn = h2_conn_mod.H2Connection(
        config=h2.config.H2Configuration(client_side=True)
    )
    conn.initiate_connection()
    conn.send_headers(1, [
        (":method", "GET"),
        (":authority", "localhost"),
        (":scheme", "http"),
        (":path", "/"),
    ], end_stream=True)

    with socket.create_connection(("127.0.0.1", port), timeout=5.0) as sock:
        sock.sendall(conn.data_to_send())
        status: int | None = None
        body = b""
        ended = False
        deadline = time.monotonic() + 5.0
        while not ended and time.monotonic() < deadline:
            data = sock.recv(65535)
            if not data:
                break
            for ev in conn.receive_data(data):
                if isinstance(ev, h2.events.ResponseReceived):
                    for k, v in ev.headers:
                        if k == b":status" or k == ":status":
                            status = int(v)
                elif isinstance(ev, h2.events.DataReceived):
                    body += ev.data
                    conn.acknowledge_received_data(
                        ev.flow_controlled_length, ev.stream_id
                    )
                elif isinstance(ev, h2.events.StreamEnded):
                    ended = True
            sock.sendall(conn.data_to_send())

    assert status == 200
    assert body == b"2"


def test_h2_two_streams_multiplexed() -> None:
    """Two concurrent streams on one connection must both complete.

    Before v1.15 the connection stored a single dispatch handle/transcoder,
    so the second HEADERS overwrote the first and one response was lost.
    """
    h2_conn_mod = pytest.importorskip("h2.connection")
    import h2.config
    import h2.events

    port = _free_port()
    _serve(port, _scope_app, h2_prior_knowledge=True)

    conn = h2_conn_mod.H2Connection(
        config=h2.config.H2Configuration(client_side=True)
    )
    conn.initiate_connection()
    conn.send_headers(1, [
        (":method", "GET"), (":authority", "localhost"),
        (":scheme", "http"), (":path", "/one"),
    ], end_stream=True)
    conn.send_headers(3, [
        (":method", "GET"), (":authority", "localhost"),
        (":scheme", "http"), (":path", "/three"),
    ], end_stream=True)

    statuses: dict[int, int] = {}
    bodies: dict[int, bytes] = {}
    ended: set[int] = set()
    with socket.create_connection(("127.0.0.1", port), timeout=5.0) as sock:
        sock.sendall(conn.data_to_send())
        deadline = time.monotonic() + 5.0
        while len(ended) < 2 and time.monotonic() < deadline:
            data = sock.recv(65535)
            if not data:
                break
            for ev in conn.receive_data(data):
                if isinstance(ev, h2.events.ResponseReceived):
                    for k, v in ev.headers:
                        if k in (b":status", ":status"):
                            statuses[ev.stream_id] = int(v)
                elif isinstance(ev, h2.events.DataReceived):
                    bodies[ev.stream_id] = bodies.get(ev.stream_id, b"") + ev.data
                    conn.acknowledge_received_data(
                        ev.flow_controlled_length, ev.stream_id
                    )
                elif isinstance(ev, h2.events.StreamEnded):
                    ended.add(ev.stream_id)
            sock.sendall(conn.data_to_send())

    assert statuses == {1: 200, 3: 200}
    assert bodies == {1: b"2", 3: b"2"}


def test_h2_two_streams_with_request_bodies() -> None:
    """Per-stream DATA routing: bodies on concurrent streams stay separate."""
    h2_conn_mod = pytest.importorskip("h2.connection")
    import h2.config
    import h2.events

    port = _free_port()
    _serve(port, _upload_app, h2_prior_knowledge=True)

    conn = h2_conn_mod.H2Connection(
        config=h2.config.H2Configuration(client_side=True)
    )
    conn.initiate_connection()
    conn.send_headers(1, [
        (":method", "POST"), (":authority", "localhost"),
        (":scheme", "http"), (":path", "/a"), ("content-length", "5"),
    ])
    conn.send_headers(3, [
        (":method", "POST"), (":authority", "localhost"),
        (":scheme", "http"), (":path", "/b"), ("content-length", "7"),
    ])
    conn.send_data(1, b"aaaaa", end_stream=True)
    conn.send_data(3, b"bbbbbbb", end_stream=True)

    bodies: dict[int, bytes] = {}
    ended: set[int] = set()
    with socket.create_connection(("127.0.0.1", port), timeout=5.0) as sock:
        sock.sendall(conn.data_to_send())
        deadline = time.monotonic() + 5.0
        while len(ended) < 2 and time.monotonic() < deadline:
            data = sock.recv(65535)
            if not data:
                break
            for ev in conn.receive_data(data):
                if isinstance(ev, h2.events.DataReceived):
                    bodies[ev.stream_id] = bodies.get(ev.stream_id, b"") + ev.data
                    conn.acknowledge_received_data(
                        ev.flow_controlled_length, ev.stream_id
                    )
                elif isinstance(ev, h2.events.StreamEnded):
                    ended.add(ev.stream_id)
            sock.sendall(conn.data_to_send())

    assert bodies == {1: b"5", 3: b"7"}


async def _ws_echo_app(scope, receive, send):
    if scope["type"] == "lifespan":
        await _lifespan(receive, send)
        return
    assert scope["type"] == "websocket"
    assert scope["http_version"] == "2"
    await receive()
    await send({"type": "websocket.accept"})
    while True:
        msg = await receive()
        if msg["type"] == "websocket.disconnect":
            return
        payload = msg.get("bytes") or msg.get("text", "")
        if isinstance(payload, str):
            payload = payload.encode()
        await send({"type": "websocket.send", "bytes": b"echo:" + payload})


def test_websocket_over_http2() -> None:
    """RFC 8441: extended CONNECT carries WebSocket frames inside DATA."""
    h2_conn_mod = pytest.importorskip("h2.connection")
    import h2.config
    import h2.events

    port = _free_port()
    _serve(port, _ws_echo_app, h2_prior_knowledge=True)

    conn = h2_conn_mod.H2Connection(
        config=h2.config.H2Configuration(client_side=True)
    )
    conn.local_settings.enable_connect_protocol = 1
    conn.initiate_connection()

    with socket.create_connection(("127.0.0.1", port), timeout=5.0) as sock:
        sock.sendall(conn.data_to_send())
        conn.send_headers(1, [
            (":method", "CONNECT"),
            (":protocol", "websocket"),
            (":scheme", "http"),
            (":path", "/ws"),
            (":authority", "localhost"),
            ("sec-websocket-version", "13"),
        ], end_stream=False)
        sock.sendall(conn.data_to_send())

        status: int | None = None
        sock.settimeout(5.0)
        while status is None:
            data = sock.recv(65535)
            for ev in conn.receive_data(data):
                if isinstance(ev, h2.events.ResponseReceived):
                    for k, v in ev.headers:
                        if k in (b":status", ":status"):
                            status = int(v)
            sock.sendall(conn.data_to_send())
        assert status == 200

        payload = b"hello"
        key = b"\x01\x02\x03\x04"
        masked = bytes(b ^ key[i % 4] for i, b in enumerate(payload))
        frame = bytes([0x81, 0x80 | len(payload)]) + key + masked
        conn.send_data(1, frame)
        sock.sendall(conn.data_to_send())

        got = b""
        while b"echo:hello" not in got:
            data = sock.recv(65535)
            for ev in conn.receive_data(data):
                if isinstance(ev, h2.events.DataReceived):
                    got += ev.data
                    conn.acknowledge_received_data(
                        ev.flow_controlled_length, ev.stream_id
                    )
            sock.sendall(conn.data_to_send())
    assert got[0] & 0x0F == 0x2  # FIN + binary
    assert got[2:] == b"echo:hello"
