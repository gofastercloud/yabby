"""Pure helpers for scripts/scan-images.sh delta-mode.

The shell scanner hands the aggregate grype findings to this module via a
`python3 -m scan_images_helpers diff <baseline.json> <current.json>` CLI
which computes NEW and RESOLVED critical vulnerabilities against the
previous scan's baseline. Pure functions only — no network, no subprocess,
no global state — so pytest can exercise the delta logic in isolation.

Data shape (both baseline and current):

    {
      "schema": 1,
      "generated_at": "2026-04-11T03:30:00Z",
      "images": ["ghcr.io/openclaw/openclaw@sha256:...", ...],
      "findings": [
        {
          "image": "ghcr.io/openclaw/openclaw@sha256:...",
          "cve": "CVE-2025-12345",
          "package": "openssl",
          "version": "3.3.0-r1",
          "severity": "Critical"
        },
        ...
      ]
    }

Deduplication key for delta comparison is `(image, cve)` — if the same
CVE hits ten packages inside one image, that's ONE vulnerability with ten
affected packages, not ten separate findings. Packages are preserved for
human-readable reporting but are not part of the identity key.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path
from typing import Any

SCHEMA_VERSION = 1


# ---------------------------------------------------------------------------
# Parsing / normalisation
# ---------------------------------------------------------------------------

def _coerce_finding(raw: Any) -> dict[str, str] | None:
    """Coerce a single raw finding into a normalised dict, or None if unusable."""
    if not isinstance(raw, dict):
        return None
    image = raw.get("image")
    cve = raw.get("cve")
    if not isinstance(image, str) or not image:
        return None
    if not isinstance(cve, str) or not cve:
        return None
    severity = raw.get("severity")
    if not isinstance(severity, str):
        severity = "Unknown"
    package = raw.get("package")
    if not isinstance(package, str):
        package = ""
    version = raw.get("version")
    if not isinstance(version, str):
        version = ""
    return {
        "image": image,
        "cve": cve,
        "package": package,
        "version": version,
        "severity": severity,
    }


def parse_scan(data: Any) -> dict[str, Any]:
    """Normalise a loaded JSON blob into {images, findings}.

    Malformed input (wrong top-level type, missing keys, wrong field
    types) degrades to an empty scan rather than raising. This keeps
    the daily scheduler robust against a corrupted baseline file: the
    next run will simply treat *everything* as new, log the full set,
    and rewrite a clean baseline.
    """
    if not isinstance(data, dict):
        return {"images": [], "findings": []}
    raw_images = data.get("images") or []
    if not isinstance(raw_images, list):
        raw_images = []
    images = [img for img in raw_images if isinstance(img, str) and img]
    raw_findings = data.get("findings") or []
    if not isinstance(raw_findings, list):
        raw_findings = []
    findings: list[dict[str, str]] = []
    for raw in raw_findings:
        coerced = _coerce_finding(raw)
        if coerced is not None:
            findings.append(coerced)
    return {"images": images, "findings": findings}


def load_scan(path: Path) -> dict[str, Any]:
    """Load + parse a scan JSON file. Missing or unreadable → empty scan."""
    try:
        raw = json.loads(path.read_text())
    except (OSError, ValueError):
        return {"images": [], "findings": []}
    return parse_scan(raw)


# ---------------------------------------------------------------------------
# Delta computation
# ---------------------------------------------------------------------------

def _critical_keys(findings: list[dict[str, str]]) -> dict[tuple[str, str], dict[str, Any]]:
    """Index Critical findings by (image, cve), folding packages together."""
    out: dict[tuple[str, str], dict[str, Any]] = {}
    for f in findings:
        if f.get("severity") != "Critical":
            continue
        key = (f["image"], f["cve"])
        entry = out.get(key)
        pkg_str = f["package"]
        if f["version"]:
            pkg_str = f"{pkg_str}@{f['version']}" if pkg_str else f["version"]
        if entry is None:
            out[key] = {
                "image": f["image"],
                "cve": f["cve"],
                "packages": [pkg_str] if pkg_str else [],
            }
        else:
            if pkg_str and pkg_str not in entry["packages"]:
                entry["packages"].append(pkg_str)
    return out


def compute_delta(
    baseline: dict[str, Any],
    current: dict[str, Any],
) -> dict[str, Any]:
    """Compute NEW + RESOLVED critical vulns between two scans.

    Deduplicated by (image, cve) — a single CVE affecting N packages in
    one image counts as ONE vulnerability.

    Returns:
        {
          "new":       [{"image", "cve", "packages": [...]}, ...],
          "resolved":  [{"image", "cve", "packages": [...]}, ...],
          "new_count": int,
          "resolved_count": int,
          "baseline_crit_count": int,
          "current_crit_count": int,
        }
    """
    b = _critical_keys(baseline.get("findings", []))
    c = _critical_keys(current.get("findings", []))

    new_keys = sorted(c.keys() - b.keys())
    resolved_keys = sorted(b.keys() - c.keys())

    new_list = [c[k] for k in new_keys]
    resolved_list = [b[k] for k in resolved_keys]

    return {
        "new": new_list,
        "resolved": resolved_list,
        "new_count": len(new_list),
        "resolved_count": len(resolved_list),
        "baseline_crit_count": len(b),
        "current_crit_count": len(c),
    }


def images_changed(baseline: dict[str, Any], current: dict[str, Any]) -> bool:
    """True when the set of scanned image refs differs between runs.

    Used by the scanner to auto-reset the baseline after a digest bump:
    if the pinned digests have changed, comparing the old-digest findings
    to the new-digest findings would surface a huge wave of bogus "new"
    CVEs (they were always there on the new image, just unseen). Better
    to treat that as a clean baseline reset.
    """
    return set(baseline.get("images") or []) != set(current.get("images") or [])


# ---------------------------------------------------------------------------
# CLI entry point — invoked from scan-images.sh
# ---------------------------------------------------------------------------

def _cli_diff(baseline_path: str, current_path: str) -> int:
    baseline = load_scan(Path(baseline_path))
    current = load_scan(Path(current_path))
    delta = compute_delta(baseline, current)
    delta["images_changed"] = images_changed(baseline, current)
    json.dump(delta, sys.stdout)
    sys.stdout.write("\n")
    return 0


def main(argv: list[str]) -> int:
    if len(argv) >= 4 and argv[1] == "diff":
        return _cli_diff(argv[2], argv[3])
    sys.stderr.write(
        "usage: python3 -m scan_images_helpers diff <baseline.json> <current.json>\n"
    )
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
