"""Gunicorn worker adapter (v1.14).

Most deployments use saltare's own ``--workers`` supervisor, but some
existing stacks are already managed by gunicorn. This module lets gunicorn
own the listener and process lifecycle while saltare owns the event loop:

    gunicorn -k saltare.workers.SaltareWorker -b 127.0.0.1:8000 main:app

Gunicorn binds the socket, imports the app, forks the worker, and passes the
listening fd to ``saltare.run(..., listen_fd=...)``. Saltare then serves on
that inherited socket with ``workers=1`` (gunicorn is the supervisor).
"""

from __future__ import annotations

try:  # pragma: no cover - exercised only when gunicorn is installed
    from gunicorn.workers.base import Worker as _GunicornWorker
except ImportError as _exc:  # pragma: no cover
    raise ImportError(
        "saltare.workers requires gunicorn: `pip install gunicorn`"
    ) from _exc


class SaltareWorker(_GunicornWorker):
    """A gunicorn worker that runs saltare's ASGI server on gunicorn's fd."""

    def run(self) -> None:
        import saltare

        listen_fd = -1
        sockets = getattr(self, "sockets", None) or []
        if sockets:
            try:
                listen_fd = sockets[0].fileno()
            except (AttributeError, OSError):
                listen_fd = -1

        host, port = "", 0
        bind = getattr(self.cfg, "bind", None) or []
        if bind and not str(bind[0]).startswith("unix:"):
            host, _, port_s = str(bind[0]).rpartition(":")
            try:
                port = int(port_s)
            except ValueError:
                port = 0

        saltare.run(
            self.wsgi,
            host=host or "127.0.0.1",
            port=port,
            workers=1,
            listen_fd=listen_fd,
        )
