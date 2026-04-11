"""Smoke tests for scripts/scan-images.sh.

These do not require grype or docker — they only exercise the pure
shell/yq pipeline that extracts image references from compose files,
plus a syntax check of the script itself.
"""

from __future__ import annotations

import os
import shutil
import subprocess
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT = REPO_ROOT / "scripts" / "scan-images.sh"


def test_scan_script_exists_and_is_executable() -> None:
    assert SCRIPT.exists(), f"missing {SCRIPT}"
    assert os.access(SCRIPT, os.X_OK), f"not executable: {SCRIPT}"


def test_scan_script_bash_syntax_ok() -> None:
    """bash -n parse check. NEVER run this under bash -x — the script
    sources secrets.env."""
    result = subprocess.run(
        ["bash", "-n", str(SCRIPT)],
        capture_output=True,
        text=True,
    )
    assert result.returncode == 0, result.stderr


@pytest.mark.skipif(shutil.which("yq") is None, reason="yq not installed")
def test_yq_extracts_images_from_compose_files() -> None:
    """The scanner relies on `yq '.services[].image'` — verify it
    actually yields the pinned image refs we expect."""
    compose_main = REPO_ROOT / "docker-compose.yml"
    assert compose_main.exists()

    result = subprocess.run(
        ["yq", ".services[].image", str(compose_main)],
        capture_output=True,
        text=True,
        check=True,
    )
    lines = [
        ln.strip()
        for ln in result.stdout.splitlines()
        if ln.strip() and ln.strip() not in {"null", "---"}
    ]
    # At least one sha256-pinned image, and every non-null entry is pinned.
    assert len(lines) >= 5, f"expected >=5 images, got {lines}"
    pinned = [ln for ln in lines if "@sha256:" in ln]
    assert pinned == lines, f"unexpected unpinned refs in main compose: {lines}"


def test_scan_script_refuses_curl_pipe_sh() -> None:
    """Regression guard: the script must never bootstrap grype via a
    remote install script. If this test ever fails, someone re-introduced
    a supply-chain vector."""
    body = SCRIPT.read_text()
    # Allow the substring inside comments/docs — detect actual command patterns.
    forbidden = [
        "curl -sSfL https://raw.githubusercontent.com/anchore/grype",
        "install.sh | sh",
        "install.sh|sh",
        "| sh\n",
    ]
    for needle in forbidden:
        assert needle not in body, f"forbidden install pattern present: {needle!r}"
