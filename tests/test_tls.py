"""TLS termination — saltare serves HTTPS when given a cert + key."""

from __future__ import annotations

import signal
import socket
import ssl
import subprocess
import threading
import time
from pathlib import Path
from typing import Any

import httpx
import pytest


async def echo_app(scope: dict, receive, send) -> None:
    assert scope["type"] == "http"
    await receive()
    body = (
        b"saltare parsed: "
        + scope["method"].encode("ascii")
        + b" "
        + scope["raw_path"]
        + b" scheme="
        + scope["scheme"].encode("ascii")
        + b"\n"
    )
    await send({
        "type": "http.response.start",
        "status": 200,
        "headers": [(b"content-type", b"text/plain; charset=utf-8")],
    })
    await send({"type": "http.response.body", "body": body})


def _free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def _generate_self_signed(tmp_path: Path) -> tuple[str, str]:
    cert = tmp_path / "cert.pem"
    key = tmp_path / "key.pem"
    subprocess.check_call(
        [
            "openssl", "req", "-x509",
            "-newkey", "rsa:2048",
            "-sha256",
            "-days", "1",
            "-nodes",
            "-keyout", str(key),
            "-out", str(cert),
            "-subj", "/CN=localhost",
            "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1",
        ],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    return str(cert), str(key)


def _generate_named(tmp_path: Path, name: str) -> tuple[str, str]:
    cert = tmp_path / f"{name}.pem"
    key = tmp_path / f"{name}.key.pem"
    subprocess.check_call(
        [
            "openssl", "req", "-x509",
            "-newkey", "rsa:2048",
            "-sha256",
            "-days", "1",
            "-nodes",
            "-keyout", str(key),
            "-out", str(cert),
            "-subj", f"/CN={name}",
            "-addext", f"subjectAltName=DNS:{name}",
        ],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    return str(cert), str(key)


def _serve_tls_in_background(app: Any, port: int, cert: str, key: str) -> None:
    from saltare import run

    threading.Thread(
        target=run,
        args=(app,),
        kwargs={
            "host": "127.0.0.1",
            "port": port,
            "ssl_certfile": cert,
            "ssl_keyfile": key,
        },
        daemon=True,
    ).start()
    deadline = time.monotonic() + 3.0
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    while time.monotonic() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.5) as raw:
                with ctx.wrap_socket(raw, server_hostname="localhost"):
                    return
        except (ConnectionRefusedError, socket.timeout, ssl.SSLError, OSError):
            time.sleep(0.1)
    pytest.fail("TLS server never became ready")


def test_https_get(tmp_path: Path) -> None:
    cert, key = _generate_self_signed(tmp_path)
    port = _free_port()
    _serve_tls_in_background(echo_app, port, cert, key)

    response = httpx.get(
        f"https://127.0.0.1:{port}/some/path",
        verify=False,
        timeout=3.0,
    )
    assert response.status_code == 200
    assert b"saltare parsed: GET /some/path" in response.content
    assert b"scheme=https" in response.content
    # Don't pin the version; just require the Server header to be present
    # and correctly prefixed. Exact-match versions rot every release.
    assert response.headers["server"].startswith("saltare/")


def test_https_keep_alive(tmp_path: Path) -> None:
    """Two requests on the same TLS connection — saltare's keep-alive path
    must work over TLS too (SSL_pending drains buffered bytes between cycles)."""
    cert, key = _generate_self_signed(tmp_path)
    port = _free_port()
    _serve_tls_in_background(echo_app, port, cert, key)

    with httpx.Client(verify=False, timeout=3.0) as client:
        r1 = client.get(f"https://127.0.0.1:{port}/first")
        r2 = client.get(f"https://127.0.0.1:{port}/second")
    assert r1.status_code == 200 and b"GET /first" in r1.content
    assert r2.status_code == 200 and b"GET /second" in r2.content


def test_tls_init_fails_with_bad_cert(tmp_path: Path) -> None:
    """A non-existent cert file should make serve() raise immediately."""
    from saltare import run

    bogus = str(tmp_path / "missing-cert.pem")
    port = _free_port()
    error: list[BaseException] = []

    def runner():
        try:
            run(
                echo_app,
                host="127.0.0.1",
                port=port,
                ssl_certfile=bogus,
                ssl_keyfile=bogus,
            )
        except BaseException as exc:
            error.append(exc)

    t = threading.Thread(target=runner, daemon=True)
    t.start()
    t.join(timeout=3.0)

    assert error, "expected serve() to raise on missing cert"
    assert isinstance(error[0], RuntimeError)
    assert "TLS init" in str(error[0]) or "tls init" in str(error[0]).lower()


def test_certfile_without_keyfile_rejected() -> None:
    """Half-set TLS args should be rejected up front, not at first connection."""
    from saltare import run

    with pytest.raises(ValueError, match="ssl_certfile and ssl_keyfile"):
        run(echo_app, host="127.0.0.1", port=_free_port(), ssl_certfile="/tmp/x")


def test_sni_selects_the_matching_certificate(tmp_path: Path) -> None:
    """v1.15: --ssl-sni-cert serves a different cert per SNI hostname."""
    import hashlib
    from saltare import run

    cert_a, key_a = _generate_named(tmp_path, "a.local")
    cert_b, key_b = _generate_named(tmp_path, "b.local")
    port = _free_port()
    threading.Thread(
        target=run,
        args=(echo_app,),
        kwargs={
            "host": "127.0.0.1",
            "port": port,
            "ssl_certfile": cert_a,
            "ssl_keyfile": key_a,
            "ssl_sni_certs": [("b.local", cert_b, key_b)],
        },
        daemon=True,
    ).start()

    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    deadline = time.monotonic() + 5.0
    while time.monotonic() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.5) as raw:
                with ctx.wrap_socket(raw, server_hostname="a.local"):
                    break
        except (ConnectionRefusedError, socket.timeout, ssl.SSLError, OSError):
            time.sleep(0.1)
    else:
        pytest.fail("SNI server never became ready")

    def sha(path: str) -> str:
        der = ssl.PEM_cert_to_DER_cert(Path(path).read_text())
        return hashlib.sha256(der).hexdigest()

    assert sha(cert_a) != sha(cert_b)
    for name, expected in (("a.local", cert_a), ("b.local", cert_b), ("other.local", cert_a)):
        with socket.create_connection(("127.0.0.1", port), timeout=5.0) as raw:
            with ctx.wrap_socket(raw, server_hostname=name) as tls:
                got = hashlib.sha256(tls.getpeercert(binary_form=True)).hexdigest()
        assert got == sha(expected), name


def test_sighup_reloads_the_certificate(tmp_path: Path) -> None:
    """v1.15: SIGHUP rebuilds the SSL_CTX from the same cert/key paths."""
    import hashlib
    import sys

    cert_a, key_a = _generate_named(tmp_path, "a.local")
    cert_b, key_b = _generate_named(tmp_path, "b.local")
    server_cert = tmp_path / "server.crt"
    server_key = tmp_path / "server.key"
    server_cert.write_bytes(Path(cert_a).read_bytes())
    server_key.write_bytes(Path(key_a).read_bytes())
    port = _free_port()
    src = f"""
import saltare
async def app(scope, receive, send):
    if scope["type"] == "lifespan":
        while True:
            msg = await receive()
            if msg["type"] == "lifespan.startup":
                await send({{"type": "lifespan.startup.complete"}})
            elif msg["type"] == "lifespan.shutdown":
                await send({{"type": "lifespan.shutdown.complete"}})
                return
    await receive()
    await send({{"type": "http.response.start", "status": 200,
                "headers": [(b"content-length", b"2")]}})
    await send({{"type": "http.response.body", "body": b"ok"}})
saltare.run(app, host="127.0.0.1", port={port},
            ssl_certfile={str(server_cert)!r}, ssl_keyfile={str(server_key)!r})
"""
    proc = subprocess.Popen([sys.executable, "-c", src],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE

    def sha(path: str) -> str:
        der = ssl.PEM_cert_to_DER_cert(Path(path).read_text())
        return hashlib.sha256(der).hexdigest()

    def peer() -> str:
        with socket.create_connection(("127.0.0.1", port), timeout=5.0) as raw:
            with ctx.wrap_socket(raw, server_hostname="a.local") as tls:
                return hashlib.sha256(tls.getpeercert(binary_form=True)).hexdigest()

    try:
        deadline = time.monotonic() + 8.0
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                pytest.fail("TLS reload server exited before binding")
            try:
                assert peer() == sha(cert_a)
                break
            except (ConnectionRefusedError, socket.timeout, ssl.SSLError, OSError):
                time.sleep(0.1)
        else:
            pytest.fail("TLS reload server never became ready")

        server_cert.write_bytes(Path(cert_b).read_bytes())
        server_key.write_bytes(Path(key_b).read_bytes())
        proc.send_signal(signal.SIGHUP)
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            try:
                if peer() == sha(cert_b):
                    break
            except (ConnectionRefusedError, socket.timeout, ssl.SSLError, OSError):
                pass
            time.sleep(0.1)
        else:
            pytest.fail("SIGHUP did not reload the certificate")
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
