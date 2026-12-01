"""Auto-reload supervisor for development.

Lifecycle:
  - Parent (this module) spawns a saltare child (`sys.executable` +
    `sys.argv` with `_SALTARE_RELOAD_CHILD=1` in env).
  - Parent polls the configured watch dirs for mtime / set changes
    every `poll_interval` seconds.
  - Detected change → SIGTERM the child (graceful drain via the
    same SIGTERM path operators use in production), wait, respawn.

We deliberately ship a poll-based watcher (no `inotify` dependency)
so the wheel keeps zero runtime extras and the watcher works inside
containers / on filesystems where inotify isn't propagated (overlayfs,
9p, NFS). Default poll interval (0.5 s) is small enough that edits
feel instant in a normal IDE flow but cheap enough to ignore — the
walk over a typical project (a few hundred .py files) takes < 1 ms.

Reload is dev-only. Production should run without `--reload` and
let your supervisor (systemd, k8s) handle restart.
"""

from __future__ import annotations

import fnmatch
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

_RELOAD_ENV_FLAG = "_SALTARE_RELOAD_CHILD"
_DEFAULT_POLL_SECS = 0.5
_DEFAULT_INCLUDES: tuple[str, ...] = ("*.py",)
# Common transient / generated paths we never want to reload on.
_DEFAULT_EXCLUDES: tuple[str, ...] = (
    "*/.git/*",
    "*/__pycache__/*",
    "*.pyc",
    "*.pyo",
    "*/.venv/*",
    "*/venv/*",
    "*/node_modules/*",
    "*/.mypy_cache/*",
    "*/.pytest_cache/*",
    "*/.ruff_cache/*",
)


def is_reload_child() -> bool:
    """True when the current process was spawned by the reload supervisor.
    Used by `saltare.run()` to short-circuit the "supervise" branch on
    the second invocation (in the child) so we just run the server."""
    return os.environ.get(_RELOAD_ENV_FLAG) == "1"


def _matches(path: str, patterns: tuple[str, ...]) -> bool:
    return any(fnmatch.fnmatch(path, pat) for pat in patterns)


def _snapshot(
    dirs: tuple[str, ...],
    includes: tuple[str, ...],
    excludes: tuple[str, ...],
) -> dict[str, int]:
    """Walk `dirs`, return {path: mtime_ns} for every file that
    matches `includes` and not `excludes`. Used to detect changes
    by simple dict comparison between consecutive ticks."""
    snap: dict[str, int] = {}
    for d in dirs:
        root = Path(d).resolve()
        if not root.exists():
            continue
        for path in root.rglob("*"):
            if not path.is_file():
                continue
            spath = str(path)
            if not _matches(spath, includes):
                continue
            if _matches(spath, excludes):
                continue
            try:
                snap[spath] = path.stat().st_mtime_ns
            except OSError:
                # File may have vanished mid-walk (rename storms during
                # `git checkout`). Skip; next tick will pick it up.
                continue
    return snap


def _diff(old: dict[str, int], new: dict[str, int]) -> list[str]:
    """List files that changed between two snapshots."""
    out = [p for p in new if new[p] != old.get(p)]
    out.extend(p for p in old if p not in new)
    return out


def _purge_pycache(dirs: tuple[str, ...]) -> None:
    """Delete `__pycache__` directories under each watched root.

    Why: PYTHONOPTIMIZE=2 (saltare's default re-exec) writes
    `.opt-2.pyc` keyed by *second-resolution* source mtime. An edit
    within 1 s of the first import leaves the cached pyc with the
    same mtime stamp as the edited source — Python serves the stale
    bytecode. Blowing away the cache before respawn guarantees the
    new child compiles from disk, which is what the user wanted when
    they hit save."""
    import shutil
    for d in dirs:
        root = Path(d).resolve()
        if not root.exists():
            continue
        for cache in root.rglob("__pycache__"):
            try:
                shutil.rmtree(cache, ignore_errors=True)
            except OSError:
                pass


def _spawn(env: dict[str, str]) -> subprocess.Popen[bytes]:
    """Re-exec saltare with the same argv. The child sees the env flag
    and runs the actual server."""
    return subprocess.Popen([sys.executable, *sys.argv], env=env)


# ---------------------------------------------------------------------------
# v1.14: inotify watcher with a polling fallback.
#
# The old supervisor re-walked the whole tree every 0.5 s. That is cheap
# for small projects but scales linearly with file count and misses
# sub-second edit bursts between polls. Linux gives us inotify for free
# through libc (no third-party dependency); macOS/containers without
# inotify keep the original snapshot loop.
# ---------------------------------------------------------------------------

_IN_MODIFY = 0x00000002
_IN_ATTRIB = 0x00000004
_IN_CLOSE_WRITE = 0x00000008
_IN_MOVED_FROM = 0x00000040
_IN_MOVED_TO = 0x00000080
_IN_CREATE = 0x00000100
_IN_DELETE = 0x00000200
_IN_DELETE_SELF = 0x00000400
_IN_MOVE_SELF = 0x00000800
_IN_IGNORED = 0x00008000
_IN_ISDIR = 0x40000000
_IN_NONBLOCK = 0o4000
_IN_CLOEXEC = 0o2000000
_IN_MASK = (
    _IN_MODIFY | _IN_ATTRIB | _IN_CLOSE_WRITE
    | _IN_MOVED_FROM | _IN_MOVED_TO | _IN_CREATE | _IN_DELETE
    | _IN_DELETE_SELF | _IN_MOVE_SELF
)


class _InotifyWatcher:
    def __init__(self, dirs, includes, excludes):
        import ctypes
        import struct

        self._struct = struct
        self._libc = ctypes.CDLL(None, use_errno=True)
        self._libc.inotify_init1.argtypes = [ctypes.c_int]
        self._libc.inotify_init1.restype = ctypes.c_int
        self._libc.inotify_add_watch.argtypes = [
            ctypes.c_int, ctypes.c_char_p, ctypes.c_uint32,
        ]
        self._libc.inotify_add_watch.restype = ctypes.c_int
        self._fd = self._libc.inotify_init1(_IN_NONBLOCK | _IN_CLOEXEC)
        if self._fd < 0:
            raise OSError("inotify_init1 failed")
        self._wd_path: dict[int, str] = {}
        self._includes = includes
        self._excludes = excludes
        for d in dirs:
            self._add_tree(d)

    def _add_tree(self, root: str) -> None:
        if not os.path.isdir(root):
            return
        for dirpath, _dirnames, _filenames in os.walk(root):
            wd = self._libc.inotify_add_watch(
                self._fd, os.fsencode(dirpath), _IN_MASK
            )
            if wd >= 0:
                self._wd_path[wd] = dirpath

    def wait(self, timeout: float) -> bool:
        import select
        try:
            ready, _, _ = select.select([self._fd], [], [], max(0.05, timeout))
        except InterruptedError:
            return False
        if not ready:
            return False
        try:
            data = os.read(self._fd, 65536)
        except BlockingIOError:
            return False
        changed = False
        off = 0
        while off + 16 <= len(data):
            wd, mask, _cookie, name_len = self._struct.unpack_from(
                "iIII", data, off
            )
            off += 16
            name = data[off:off + name_len].split(b"\0", 1)[0]
            off += name_len
            base = self._wd_path.get(wd, "")
            path = os.path.join(base, os.fsdecode(name)) if name else base
            if mask & _IN_ISDIR and mask & (_IN_CREATE | _IN_MOVED_TO):
                self._add_tree(path)
            if mask & (_IN_DELETE_SELF | _IN_MOVE_SELF | _IN_IGNORED):
                self._wd_path.pop(wd, None)
            if not path:
                continue
            if not _matches(path, self._includes):
                continue
            if _matches(path, self._excludes):
                continue
            changed = True
        return changed

    def close(self) -> None:
        try:
            os.close(self._fd)
        except OSError:
            pass


def _make_inotify(dirs, includes, excludes) -> _InotifyWatcher | None:
    if not sys.platform.startswith("linux"):
        return None
    try:
        return _InotifyWatcher(dirs, includes, excludes)
    except Exception:
        return None


def _terminate(child: subprocess.Popen[bytes], grace_secs: float = 5.0) -> None:
    """SIGTERM the child + wait. SIGKILL if it doesn't exit in `grace_secs`.
    Mirrors the saltare-in-prod shutdown pattern: signal → drain →
    fall back to force-kill."""
    if child.poll() is not None:
        return
    try:
        child.send_signal(signal.SIGTERM)
    except ProcessLookupError:
        return
    try:
        child.wait(timeout=grace_secs)
    except subprocess.TimeoutExpired:
        sys.stderr.write(
            f"saltare reload: child {child.pid} did not exit in "
            f"{grace_secs}s; SIGKILL\n"
        )
        try:
            child.kill()
        except ProcessLookupError:
            pass
        try:
            child.wait(timeout=2.0)
        except subprocess.TimeoutExpired:
            pass


def _reload_child(
    old: subprocess.Popen[bytes],
    env: dict[str, str],
    *,
    zero_downtime: bool,
) -> subprocess.Popen[bytes]:
    """Start the replacement child, then retire the old one.

    With SO_REUSEPORT the new generation binds the same port while the old
    one is still serving; once it has stayed alive briefly we SIGTERM the old
    and let its connections drain. On UDS / non-reuse platforms this falls
    back to stop-then-start.
    """
    if not zero_downtime:
        _terminate(old)
        return _spawn(env)

    new_child = _spawn(env)
    # A syntax error / port conflict kills the child within a few hundred ms.
    # Give it long enough to either bind or fail, then keep the old generation
    # if the new one did not survive.
    deadline = time.monotonic() + 1.0
    while time.monotonic() < deadline:
        if new_child.poll() is not None:
            sys.stderr.write(
                "saltare reload: new child exited before it was ready; "
                "keeping the previous one\n"
            )
            return old
        time.sleep(0.1)
    _terminate(old)
    return new_child


def supervise(
    reload_dirs: tuple[str, ...] = (".",),
    includes: tuple[str, ...] = _DEFAULT_INCLUDES,
    excludes: tuple[str, ...] = _DEFAULT_EXCLUDES,
    poll_secs: float = _DEFAULT_POLL_SECS,
) -> int:
    """Parent reload loop. Returns the child's last exit code on a
    clean parent shutdown (Ctrl-C / SIGTERM). Never returns under
    normal use — the child is what serves traffic."""
    env = os.environ.copy()
    env[_RELOAD_ENV_FLAG] = "1"
    # v1.15: zero-downtime reload on TCP. SO_REUSEPORT lets the replacement
    # bind before the old generation drains. UDS cannot share a path, so it
    # keeps the stop-then-start behaviour.
    zero_downtime = "--uds" not in sys.argv
    if zero_downtime:
        env["SALTARE_REUSE_PORT"] = "1"
    watcher = _make_inotify(reload_dirs, includes, excludes)
    if watcher is not None:
        def wait_for_change() -> bool:
            return watcher.wait(poll_secs)

        sys.stderr.write(
            f"saltare reload: watching {', '.join(reload_dirs)} (inotify)\n"
        )
    else:
        snap = _snapshot(reload_dirs, includes, excludes)

        def wait_for_change() -> bool:
            nonlocal snap
            new_snap = _snapshot(reload_dirs, includes, excludes)
            changed = bool(_diff(snap, new_snap))
            snap = new_snap
            return changed

        sys.stderr.write(
            f"saltare reload: watching {len(snap)} file(s) under "
            f"{', '.join(reload_dirs)} (poll {poll_secs}s)\n"
        )
    child = _spawn(env)

    # Forward SIGTERM (systemd / docker / k8s graceful shutdown) to the
    # child so the dev-mode supervisor exits the same way prod does.
    # Without this the parent dies mid-loop and orphans the child;
    # PID-1 cleanup in containers usually catches it but the shutdown
    # path is racy and the access-log line for the in-flight request
    # never makes it to stderr. The handler raises KeyboardInterrupt
    # so we share the cleanup code path with Ctrl-C.
    def _on_sigterm(_signum: int, _frame: object) -> None:
        raise KeyboardInterrupt
    try:
        signal.signal(signal.SIGTERM, _on_sigterm)
    except (ValueError, OSError):
        # Non-main thread or unsupported on this platform — best effort.
        pass

    last_exit = 0
    try:
        while True:
            changed = wait_for_change()
            if child.poll() is not None:
                last_exit = child.returncode
                if last_exit not in (0, -signal.SIGTERM, -signal.SIGINT):
                    sys.stderr.write(
                        f"saltare reload: child exited with code {last_exit}; "
                        f"waiting for next file change to retry\n"
                    )
                    # Wait for a code change before respawning so a
                    # syntax-error crash doesn't restart-loop the screen.
                    while not wait_for_change():
                        pass
                _purge_pycache(reload_dirs)
                child = _spawn(env)
                continue
            if changed:
                sys.stderr.write("saltare reload: change detected; restarting\n")
                _purge_pycache(reload_dirs)
                child = _reload_child(child, env, zero_downtime=zero_downtime)
    except KeyboardInterrupt:
        sys.stderr.write("saltare reload: shutting down\n")
        _terminate(child)
        return last_exit
    finally:
        if watcher is not None:
            watcher.close()
        # Belt and braces — always clean up the child on exit.
        if child.poll() is None:
            _terminate(child)
