"""Lightweight checks for the v1.15 developer tools."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path


def test_free_threaded_benchmark_help() -> None:
    root = Path(__file__).resolve().parents[1]
    result = subprocess.run(
        [sys.executable, str(root / "benchmarks" / "free_threaded.py"), "--help"],
        capture_output=True,
        text=True,
        timeout=30,
    )
    assert result.returncode == 0
    assert "--free-python" in result.stdout
