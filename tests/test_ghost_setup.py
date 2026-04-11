"""Unit tests for scripts/ghost-setup.sh structural invariants.

ghost-setup.sh is a shell script with embedded Node.js, so there is no
Python function we can import. These tests statically inspect the file
to catch accidental regressions in the pieces we care about:

- The default "Powered by OpenDeclawed" footer has the expected shape
  (contains the project repo link, is a single <div> block, doesn't
  accidentally pull in an external script or tracking pixel).
- The powered-by footer is wired into BOTH call sites (idempotent
  early-exit AND full-run path).
- Operators can override the footer via OPENDECLAWED_BLOG_FOOTER_HTML.
"""

from __future__ import annotations

import re
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
GHOST_SETUP = REPO_ROOT / "scripts" / "ghost-setup.sh"


@pytest.fixture(scope="module")
def ghost_setup_text() -> str:
    return GHOST_SETUP.read_text(encoding="utf-8")


class TestPoweredByFooterDefault:
    def test_default_footer_links_to_opendeclawed_repo(self, ghost_setup_text: str) -> None:
        # Pull the default footer literal out of the shell file.
        # Bash single-quoted strings can't contain a single quote, so [^']*
        # is a correct and unambiguous match.
        m = re.search(
            r"DEFAULT_POWERED_BY_FOOTER='([^']*)'",
            ghost_setup_text,
            re.DOTALL,
        )
        assert m is not None, "DEFAULT_POWERED_BY_FOOTER literal not found"
        footer = m.group(1)
        assert "github.com/gofastercloud/opendeclawed" in footer
        assert "Powered by" in footer
        assert footer.strip().startswith("<div")
        assert footer.strip().endswith("</div>")

    def test_default_footer_has_no_external_scripts(self, ghost_setup_text: str) -> None:
        # The footer ships into every rendered page — make sure nobody
        # quietly adds a <script src>, tracking pixel, or iframe.
        # Bash single-quoted strings can't contain a single quote, so [^']*
        # is a correct and unambiguous match.
        m = re.search(
            r"DEFAULT_POWERED_BY_FOOTER='([^']*)'",
            ghost_setup_text,
            re.DOTALL,
        )
        assert m is not None
        footer = m.group(1).lower()
        for banned in ("<script", "<iframe", "<img ", "onload=", "onerror="):
            assert banned not in footer, f"footer contains banned token: {banned}"


class TestPoweredByFooterWiring:
    def test_function_defined_once(self, ghost_setup_text: str) -> None:
        # There should be exactly one function definition.
        defs = re.findall(r"^apply_powered_by_footer\(\)", ghost_setup_text, re.MULTILINE)
        assert len(defs) == 1

    def test_called_from_idempotent_early_exit_path(self, ghost_setup_text: str) -> None:
        # Idempotent early-exit runs apply_site_settings AND apply_powered_by_footer.
        early = re.search(
            r"Existing GHOST_ADMIN_API_KEY verified.*?exit 0",
            ghost_setup_text,
            re.DOTALL,
        )
        assert early is not None, "early-exit block not found"
        assert "apply_powered_by_footer" in early.group(0)

    def test_called_from_full_run_path(self, ghost_setup_text: str) -> None:
        # Full-run path: after apply_site_settings step 9, before welcome post step 10.
        full = re.search(
            r"# ── 9\. Apply site title.*?# ── 10\. Replace Ghost",
            ghost_setup_text,
            re.DOTALL,
        )
        assert full is not None, "step 9→10 block not found"
        assert "apply_powered_by_footer" in full.group(0)


class TestPoweredByFooterOverride:
    def test_env_override_supported(self, ghost_setup_text: str) -> None:
        # Operators can override the footer via OPENDECLAWED_BLOG_FOOTER_HTML
        # loaded from secrets.env. The function must honour it.
        assert "OPENDECLAWED_BLOG_FOOTER_HTML" in ghost_setup_text

    def test_skip_escape_hatch_supported(self, ghost_setup_text: str) -> None:
        assert "GHOST_SKIP_POWERED_BY" in ghost_setup_text
