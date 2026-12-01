"""Compare the GIL and free-threaded CPython builds.

Runs the normal benchmark harness twice — once with a regular interpreter and
once with a free-threaded (``python3.15t``) interpreter — and prints both
tables. Each interpreter must have saltare + FastAPI + the benchmark extras
installed; build a free-threaded wheel with cibuildwheel/uv first.

Example:
    python benchmarks/free_threaded.py \
        --gil-python .venv/bin/python \
        --free-python .venv315t/bin/python
"""

from __future__ import annotations

import argparse
import subprocess
import sys


def _run(python: str, args: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [python, "-m", "benchmarks.bench", *args],
        capture_output=True,
        text=True,
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--gil-python", default=sys.executable,
                        help="interpreter with the GIL build (default: this one)")
    parser.add_argument("--free-python", required=True,
                        help="free-threaded interpreter (e.g. python3.15t)")
    parser.add_argument("--requests", type=int, default=None,
                        help="passed through to benchmarks.bench")
    parser.add_argument("--concurrency", type=int, default=None)
    parser.add_argument("--per-client", type=int, default=None)
    parser.add_argument("--idle-connections", type=int, default=None)
    args = parser.parse_args(argv)

    passthrough: list[str] = []
    for flag, value in (
        ("--requests", args.requests),
        ("--concurrency", args.concurrency),
        ("--per-client", args.per_client),
        ("--idle-connections", args.idle_connections),
    ):
        if value is not None:
            passthrough.extend([flag, str(value)])

    for label, python in (("GIL build", args.gil_python),
                          ("free-threaded build", args.free_python)):
        result = _run(python, passthrough)
        print(f"\n===== {label}: {python} =====")
        if result.returncode != 0:
            print(result.stdout)
            print(result.stderr, file=sys.stderr)
            return result.returncode
        print(result.stdout.rstrip())
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
