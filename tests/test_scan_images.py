"""Smoke tests for scripts/scan-images.sh.

These do not require grype or docker — they exercise:
  1. The pure shell/yq pipeline that extracts image references from compose files
  2. The bash syntax of the scanner script itself
  3. The pure-Python delta-mode helpers in scripts/scan_images_helpers.py
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
from pathlib import Path

import pytest

import scan_images_helpers as sih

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
    #
    # Exception: images BUILT locally from source in this repo cannot be
    # pre-pinned to a registry digest in git because the digest doesn't
    # exist until the image is built (and for opendeclawed/* that happens
    # at deploy time via scripts/install-launchd.sh, which overwrites the
    # image: line with a fresh digest). The supply-chain rule — "every
    # image from an external registry is SHA256-pinned" — still applies
    # in full force; the allowance here is narrow and explicit.
    assert len(lines) >= 5, f"expected >=5 images, got {lines}"
    external = [ln for ln in lines if not ln.startswith("opendeclawed/")]
    pinned = [ln for ln in external if "@sha256:" in ln]
    assert pinned == external, (
        f"unexpected unpinned external refs in main compose: {external}"
    )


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


# ---------------------------------------------------------------------------
# Delta-mode helpers (scripts/scan_images_helpers.py)
# ---------------------------------------------------------------------------

IMG_A = "ghcr.io/openclaw/openclaw@sha256:aaaa"
IMG_B = "ghost@sha256:bbbb"


def _crit(image: str, cve: str, pkg: str = "pkg", version: str = "1.0") -> dict:
    return {
        "image": image,
        "cve": cve,
        "package": pkg,
        "version": version,
        "severity": "Critical",
    }


def _scan(images: list[str], findings: list[dict]) -> dict:
    return {"schema": 1, "images": images, "findings": findings}


def test_delta_empty_baseline_all_new() -> None:
    baseline = _scan([IMG_A], [])
    current = _scan(
        [IMG_A],
        [_crit(IMG_A, f"CVE-2026-{i:04d}") for i in range(5)],
    )
    delta = sih.compute_delta(baseline, current)
    assert delta["new_count"] == 5
    assert delta["resolved_count"] == 0
    assert delta["baseline_crit_count"] == 0
    assert delta["current_crit_count"] == 5


def test_delta_all_resolved_nothing_new() -> None:
    findings = [_crit(IMG_A, f"CVE-2026-{i:04d}") for i in range(5)]
    baseline = _scan([IMG_A], findings)
    # Keep 3, drop 2 → 0 new, 2 resolved
    current = _scan([IMG_A], findings[:3])
    delta = sih.compute_delta(baseline, current)
    assert delta["new_count"] == 0
    assert delta["resolved_count"] == 2


def test_delta_pure_additions() -> None:
    old = [_crit(IMG_A, f"CVE-2026-{i:04d}") for i in range(5)]
    more = old + [_crit(IMG_A, "CVE-2026-9001"), _crit(IMG_A, "CVE-2026-9002")]
    delta = sih.compute_delta(_scan([IMG_A], old), _scan([IMG_A], more))
    assert delta["new_count"] == 2
    assert delta["resolved_count"] == 0
    assert {f["cve"] for f in delta["new"]} == {"CVE-2026-9001", "CVE-2026-9002"}


def test_delta_mixed_add_and_remove() -> None:
    old = [_crit(IMG_A, f"CVE-2026-{i:04d}") for i in range(5)]
    # keep 3 of old + 2 genuinely new CVEs
    current = old[:3] + [
        _crit(IMG_A, "CVE-2026-5555"),
        _crit(IMG_A, "CVE-2026-6666"),
    ]
    delta = sih.compute_delta(_scan([IMG_A], old), _scan([IMG_A], current))
    assert delta["new_count"] == 2
    assert delta["resolved_count"] == 2
    assert {f["cve"] for f in delta["new"]} == {"CVE-2026-5555", "CVE-2026-6666"}


def test_delta_dedupes_same_cve_across_many_packages() -> None:
    """A single CVE affecting 10 packages in one image is ONE vulnerability."""
    baseline = _scan([IMG_A], [])
    current = _scan(
        [IMG_A],
        [
            _crit(IMG_A, "CVE-2026-1111", pkg=f"pkg{i}", version=f"{i}.0")
            for i in range(10)
        ],
    )
    delta = sih.compute_delta(baseline, current)
    assert delta["new_count"] == 1
    assert delta["current_crit_count"] == 1
    assert len(delta["new"][0]["packages"]) == 10


def test_delta_same_cve_different_images_are_distinct() -> None:
    """Same CVE ID but on two different images → two separate vulnerabilities."""
    baseline = _scan([IMG_A, IMG_B], [])
    current = _scan(
        [IMG_A, IMG_B],
        [_crit(IMG_A, "CVE-2026-1111"), _crit(IMG_B, "CVE-2026-1111")],
    )
    delta = sih.compute_delta(baseline, current)
    assert delta["new_count"] == 2


def test_delta_ignores_non_critical_findings() -> None:
    high = dict(_crit(IMG_A, "CVE-2026-HIGH"))
    high["severity"] = "High"
    med = dict(_crit(IMG_A, "CVE-2026-MED"))
    med["severity"] = "Medium"
    current = _scan([IMG_A], [high, med, _crit(IMG_A, "CVE-2026-CRIT")])
    delta = sih.compute_delta(_scan([IMG_A], []), current)
    assert delta["new_count"] == 1
    assert delta["new"][0]["cve"] == "CVE-2026-CRIT"


def test_parse_scan_malformed_top_level() -> None:
    assert sih.parse_scan("not a dict") == {"images": [], "findings": []}
    assert sih.parse_scan(None) == {"images": [], "findings": []}
    assert sih.parse_scan([1, 2, 3]) == {"images": [], "findings": []}


def test_parse_scan_malformed_findings_entries() -> None:
    raw = {
        "images": [IMG_A, 123, None, ""],  # non-str entries dropped
        "findings": [
            {"image": IMG_A, "cve": "CVE-1", "severity": "Critical"},
            {"image": IMG_A},            # missing cve → dropped
            {"cve": "CVE-X"},            # missing image → dropped
            "not a dict",                 # → dropped
            None,                         # → dropped
            {"image": IMG_A, "cve": "CVE-2", "severity": 99},  # severity coerced
        ],
    }
    parsed = sih.parse_scan(raw)
    assert parsed["images"] == [IMG_A]
    assert len(parsed["findings"]) == 2
    assert parsed["findings"][1]["severity"] == "Unknown"


def test_load_scan_missing_file(tmp_path: Path) -> None:
    missing = tmp_path / "does-not-exist.json"
    scan = sih.load_scan(missing)
    assert scan == {"images": [], "findings": []}


def test_load_scan_malformed_json(tmp_path: Path) -> None:
    bad = tmp_path / "bad.json"
    bad.write_text("{not valid json")
    scan = sih.load_scan(bad)
    assert scan == {"images": [], "findings": []}


def test_images_changed_detects_digest_bump() -> None:
    old = _scan([IMG_A], [])
    new = _scan(["ghcr.io/openclaw/openclaw@sha256:cccc"], [])
    assert sih.images_changed(old, new) is True
    assert sih.images_changed(old, _scan([IMG_A], [])) is False


def test_cli_diff_writes_json(tmp_path: Path) -> None:
    baseline_path = tmp_path / "b.json"
    current_path = tmp_path / "c.json"
    baseline_path.write_text(json.dumps(_scan([IMG_A], [])))
    current_path.write_text(
        json.dumps(_scan([IMG_A], [_crit(IMG_A, "CVE-2026-NEW")]))
    )
    result = subprocess.run(
        [
            "python3",
            "-m",
            "scan_images_helpers",
            "diff",
            str(baseline_path),
            str(current_path),
        ],
        cwd=str(REPO_ROOT / "scripts"),
        capture_output=True,
        text=True,
        check=True,
    )
    payload = json.loads(result.stdout)
    assert payload["new_count"] == 1
    assert payload["resolved_count"] == 0
    assert payload["images_changed"] is False
