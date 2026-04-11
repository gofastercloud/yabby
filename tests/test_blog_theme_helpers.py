"""Unit tests for scripts/blog_theme_helpers.py.

Pure-function tests only — no network, no subprocess, no external
state. Catalogue-parsing, SHA256 verification, and the zip-repack
logic are all covered here. The test for the shell catalogue format
statically inspects scripts/ghost-setup.sh so a broken catalogue row
fails CI before we ever push to a live blog.
"""

from __future__ import annotations

import hashlib
import re
import zipfile
from pathlib import Path

import pytest

import blog_theme_helpers as bth  # noqa: E402  (sys.path shim in conftest)

REPO_ROOT = Path(__file__).resolve().parent.parent
GHOST_SETUP = REPO_ROOT / "scripts" / "ghost-setup.sh"


# ---------------------------------------------------------------------------
# parse_catalogue
# ---------------------------------------------------------------------------

class TestParseCatalogue:
    def test_single_row(self) -> None:
        rows = bth.parse_catalogue(f"casper|5.10.1|{'a' * 64}")
        assert len(rows) == 1
        assert rows[0] == {"name": "casper", "version": "5.10.1", "sha256": "a" * 64}

    def test_multi_row_backslash_continuation(self) -> None:
        raw = f"casper|5.10.1|{'a' * 64}\\\nother|1.2.3|{'b' * 64}"
        rows = bth.parse_catalogue(raw)
        assert [r["name"] for r in rows] == ["casper", "other"]

    def test_empty_input(self) -> None:
        assert bth.parse_catalogue("") == []

    def test_rejects_wrong_field_count(self) -> None:
        with pytest.raises(ValueError, match="malformed"):
            bth.parse_catalogue("casper|5.10.1")

    def test_rejects_empty_field(self) -> None:
        with pytest.raises(ValueError, match="empty field"):
            bth.parse_catalogue(f"casper||{'a' * 64}")

    def test_rejects_short_sha(self) -> None:
        with pytest.raises(ValueError, match="not a sha256"):
            bth.parse_catalogue("casper|5.10.1|deadbeef")

    def test_rejects_non_hex_sha(self) -> None:
        with pytest.raises(ValueError, match="not a sha256"):
            # 64 chars but contains 'z'
            bth.parse_catalogue("casper|5.10.1|" + "z" * 64)


# ---------------------------------------------------------------------------
# find_theme
# ---------------------------------------------------------------------------

class TestFindTheme:
    @pytest.fixture
    def rows(self) -> list[dict[str, str]]:
        return [
            {"name": "casper", "version": "5.10.1", "sha256": "a" * 64},
            {"name": "edition", "version": "1.2.0", "sha256": "b" * 64},
        ]

    def test_exact_match(self, rows: list[dict[str, str]]) -> None:
        r = bth.find_theme(rows, "edition")
        assert r is not None and r["name"] == "edition"

    def test_falls_back_to_casper(self, rows: list[dict[str, str]]) -> None:
        r = bth.find_theme(rows, "does-not-exist")
        assert r is not None and r["name"] == "casper"

    def test_fallback_missing_returns_none(self) -> None:
        rows = [{"name": "edition", "version": "1.2.0", "sha256": "b" * 64}]
        assert bth.find_theme(rows, "missing", fallback="missing2") is None


# ---------------------------------------------------------------------------
# SHA256 verification
# ---------------------------------------------------------------------------

class TestSha256:
    def test_roundtrip(self, tmp_path: Path) -> None:
        f = tmp_path / "blob.bin"
        f.write_bytes(b"hello world")
        expected = hashlib.sha256(b"hello world").hexdigest()
        assert bth.sha256_of_file(f) == expected
        bth.verify_sha256(f, expected)  # no raise

    def test_mismatch_raises(self, tmp_path: Path) -> None:
        f = tmp_path / "blob.bin"
        f.write_bytes(b"hello world")
        with pytest.raises(ValueError, match="SHA256 mismatch"):
            bth.verify_sha256(f, "0" * 64)


# ---------------------------------------------------------------------------
# repack_strip_prefix
# ---------------------------------------------------------------------------

class TestRepack:
    def _build_zip(self, path: Path, entries: dict[str, bytes]) -> None:
        with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
            for name, data in entries.items():
                z.writestr(name, data)

    def test_strips_single_top_level_dir(self, tmp_path: Path) -> None:
        src = tmp_path / "src.zip"
        dst = tmp_path / "dst.zip"
        self._build_zip(src, {
            "Casper-5.10.1/package.json": b'{"name":"casper"}',
            "Casper-5.10.1/index.hbs":    b"<html/>",
            "Casper-5.10.1/assets/css/style.css": b"body{}",
        })
        summary = bth.repack_strip_prefix(src, dst)
        assert summary["prefix"] == "Casper-5.10.1/"
        assert summary["count"] == 3
        with zipfile.ZipFile(dst, "r") as z:
            names = set(z.namelist())
            assert "package.json" in names
            assert "index.hbs" in names
            assert "assets/css/style.css" in names
            assert not any(n.startswith("Casper-5.10.1/") for n in names)

    def test_flat_input_passes_through(self, tmp_path: Path) -> None:
        src = tmp_path / "src.zip"
        dst = tmp_path / "dst.zip"
        self._build_zip(src, {
            "package.json": b"{}",
            "index.hbs":    b"<html/>",
        })
        summary = bth.repack_strip_prefix(src, dst)
        assert summary["prefix"] == "(none)"
        with zipfile.ZipFile(dst, "r") as z:
            assert set(z.namelist()) == {"package.json", "index.hbs"}

    def test_empty_zip_raises(self, tmp_path: Path) -> None:
        src = tmp_path / "empty.zip"
        with zipfile.ZipFile(src, "w"):
            pass
        with pytest.raises(ValueError, match="empty zip"):
            bth.repack_strip_prefix(src, tmp_path / "dst.zip")

    def test_content_preserved_byte_for_byte(self, tmp_path: Path) -> None:
        src = tmp_path / "src.zip"
        dst = tmp_path / "dst.zip"
        payload = b"hello world" * 1000
        self._build_zip(src, {
            "Wrap-1.0/data.bin": payload,
        })
        bth.repack_strip_prefix(src, dst)
        with zipfile.ZipFile(dst, "r") as z:
            assert z.read("data.bin") == payload


# ---------------------------------------------------------------------------
# Catalogue in scripts/ghost-setup.sh is well-formed
# ---------------------------------------------------------------------------

class TestShellCatalogueInvariants:
    """Statically verify the BLOG_THEME_CATALOGUE literal in the shell file.

    These tests catch typos / bad pins before we ever try to install
    them on a live blog. Dynamically downloading + re-hashing is out
    of scope — that's a live-install test.
    """

    @pytest.fixture(scope="class")
    def catalogue_raw(self) -> str:
        text = GHOST_SETUP.read_text(encoding="utf-8")
        m = re.search(
            r'BLOG_THEME_CATALOGUE="\\?\n(.*?)"\n',
            text,
            re.DOTALL,
        )
        assert m is not None, "BLOG_THEME_CATALOGUE literal not found"
        return m.group(1)

    def test_parses(self, catalogue_raw: str) -> None:
        rows = bth.parse_catalogue(catalogue_raw)
        assert len(rows) >= 1

    def test_casper_is_present(self, catalogue_raw: str) -> None:
        rows = bth.parse_catalogue(catalogue_raw)
        assert any(r["name"] == "casper" for r in rows)

    def test_all_versions_are_pinned_not_floating(self, catalogue_raw: str) -> None:
        rows = bth.parse_catalogue(catalogue_raw)
        for r in rows:
            # Must be a specific version, not "latest", "main", etc.
            assert r["version"] not in {"latest", "main", "master", "HEAD"}
            # Loose semver check — at least one dot separator.
            assert "." in r["version"]
