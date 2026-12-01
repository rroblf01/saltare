"""Single-worker Daphne launcher used by the bench harness.

Daphne is the ASGI server that ships with Django Channels and the direct
predecessor saltare targets for Channels deployments. It is Twisted-based,
so its RSS/throughput profile is a useful fourth point next to uvicorn and
granian.

Daphne is an optional dep; the harness only invokes this launcher when
``benchmarks.bench`` is run with ``--include-daphne`` (and daphne is installed
in the bench image — see the Dockerfile bench stage).
"""

import os

# Import the FastAPI app at module level so the RSS reading reflects the same
# import footprint as the other launchers (see run_granian.py).
from benchmarks.app import app as _app  # noqa: F401


def main() -> None:
    from daphne.cli import CommandLineInterface

    port = os.environ.get("BENCH_PORT", "8000")
    CommandLineInterface().run([
        "-b", "127.0.0.1",
        "-p", port,
        "--verbosity", "0",
        "benchmarks.app:app",
    ])


if __name__ == "__main__":
    main()
