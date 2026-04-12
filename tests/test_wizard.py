"""Unit tests for pure functions in scripts/wizard.py.

These tests deliberately avoid the Rich TUI, SSH/tmux machinery, and
anything that touches a real mlx-vlm server or Ghost container. We only
exercise helpers that are safe to call in isolation and whose behaviour
we actually depend on in production.

The wizard is imported via the `conftest.py` sys.path shim.
"""

from __future__ import annotations

import json

import pytest

import wizard  # noqa: E402  (import resolution happens via conftest)


# ---------------------------------------------------------------------------
# slugify_email — the docstring examples, verbatim
# ---------------------------------------------------------------------------

class TestSlugifyEmail:
    @pytest.mark.parametrize(
        "name,expected",
        [
            ("Yabby", "yabby"),
            ("Mac Mini", "mac_mini"),
            ("C-3PO", "c_3po"),
            ("Jean-Luc Picard", "jean_luc_picard"),
            ("Bob 2.0", "bob_2_0"),
            ("Déclau", "declau"),
        ],
    )
    def test_docstring_cases(self, name, expected):
        assert wizard.slugify_email(name) == expected

    def test_empty_falls_back_to_assistant(self):
        assert wizard.slugify_email("") == "assistant"

    def test_none_falls_back_to_assistant(self):
        assert wizard.slugify_email(None) == "assistant"

    def test_punctuation_only_input_falls_back(self):
        assert wizard.slugify_email("!!!...") == "assistant"


# ---------------------------------------------------------------------------
# _shell_escape round-trip (v0.7.2+: double-quoting format)
# ---------------------------------------------------------------------------

class TestShellEscapeRoundTrip:
    @pytest.mark.parametrize(
        "value",
        [
            "simple",
            "with spaces",
            "with 'single' quotes",
            "with \"double\" quotes",
            "mixed 'a' \"b\" value",
            "multi\nline\nvalue",
            "trailing newline\n",
            "unicode: Déclau é ñ 中",
            "pipe | and & ampersand",
            "$VAR and `backtick` and ${CURLY}",
            "",  # empty string
            "'",  # lone single quote
            "''",  # two single quotes
        ],
    )
    def test_round_trip(self, value, tmp_path):
        """_shell_escape produces a value that _read_secrets_file can
        parse back to the original. Tests the full file-based round-trip
        because the escape format (double-quoting for values with special
        chars, bare for simple values) is designed for the file-level
        write+read cycle, not a standalone unescape function."""
        escaped = wizard._shell_escape(value)
        # No bash-escape sequences (the old '\'' trick that broke
        # Docker Compose's env_file parser).
        assert "'\\'" not in escaped
        # Write to a temp file in the same format _write_secrets_file uses.
        f = tmp_path / "test.env"
        f.write_text(f"TEST_KEY={escaped}\n")
        # Read it back via _read_secrets_file (monkeypatch the path).
        original_path = wizard.SECRETS_FILE
        wizard.SECRETS_FILE = f
        try:
            result = wizard._read_secrets_file()
        finally:
            wizard.SECRETS_FILE = original_path
        assert result.get("TEST_KEY") == value, (
            f"round-trip failed for {value!r}: escaped={escaped!r}, "
            f"read back={result.get('TEST_KEY')!r}"
        )

    def test_bash_parses_escaped_form(self, tmp_path):
        """The escaped form must be parseable by bash as a single token
        with the same bytes — run bash to verify."""
        import subprocess
        value = "Yabby's blog: a \"cynical\" look at ${things}\nand newlines"
        escaped = wizard._shell_escape(value)
        probe = tmp_path / "probe.sh"
        probe.write_text(f"V={escaped}\nprintf '%s' \"$V\"\n")
        out = subprocess.run(
            ["bash", str(probe)], capture_output=True, text=True, check=True,
        ).stdout
        assert out == value


# ---------------------------------------------------------------------------
# _read_secrets_file / _write_secrets_file round-trip
# ---------------------------------------------------------------------------

class TestSecretsFileIO:
    @pytest.fixture(autouse=True)
    def _redirect_secrets_file(self, tmp_path, monkeypatch):
        """Point wizard's module-global SECRETS_FILE at a tmp path so
        these tests never touch the real ~/.yabby/secrets.env."""
        fake = tmp_path / "secrets.env"
        monkeypatch.setattr(wizard, "SECRETS_FILE", fake)
        return fake

    def test_empty_read_returns_empty_dict(self):
        assert wizard._read_secrets_file() == {}

    def test_write_then_read_simple(self):
        wizard._write_secrets_file({"KEY": "value"})
        assert wizard._read_secrets_file() == {"KEY": "value"}

    def test_round_trip_hairy_values(self):
        entries = {
            "SIMPLE":      "plain",
            "WITH_SPACES": "hello world",
            "WITH_QUOTES": "it's \"mixed\"",
            "MULTILINE":   "line1\nline2\nline3",
            "UNICODE":     "Déclau é ñ 中 🦀",
            "EMPTY":       "",
            "DOLLAR":      "$HOME/.yabby",
        }
        wizard._write_secrets_file(entries)
        restored = wizard._read_secrets_file()
        assert restored == entries

    def test_write_sets_0600_mode(self, _redirect_secrets_file):
        wizard._write_secrets_file({"K": "v"})
        mode = _redirect_secrets_file.stat().st_mode & 0o777
        assert mode == 0o600, f"expected 0o600, got {oct(mode)}"

    def test_read_tolerates_comments_and_blank_lines(self, _redirect_secrets_file):
        _redirect_secrets_file.write_text(
            "# leading comment\n"
            "\n"
            "KEY1='value1'\n"
            "# mid comment\n"
            "KEY2='value2'\n"
            "\n",
        )
        assert wizard._read_secrets_file() == {"KEY1": "value1", "KEY2": "value2"}

    def test_read_tolerates_bare_values(self, _redirect_secrets_file):
        """Hand-edited secrets.env may have bare values, not single-quoted."""
        _redirect_secrets_file.write_text("KEY=bareval\n")
        assert wizard._read_secrets_file() == {"KEY": "bareval"}


# NOTE: tests for _call_mlx_json / generate_blog_title_tagline /
# GHOST_BLOG_TITLE live on the feat/blog-title-tagline-admin-creds branch
# (PR #6). Once that PR merges into development, a follow-up commit on
# this suite will add mlx-vlm-mocked coverage for the blog generation
# helpers. Keeping this test file limited to the helpers currently on
# development so the CI gate lights up green on the OSS-readiness PR.


# ---------------------------------------------------------------------------
# Seed file validation — load_seed + validate_seed happy/sad paths
# ---------------------------------------------------------------------------

def _minimal_valid_seed() -> dict:
    return {
        "version": wizard.SEED_SCHEMA_VERSION,
        "config": {
            "DOMAIN":           "example.com",
            "OWNER_EMAIL":      "me@example.com",
            "ASSISTANT_EMAIL":  "bot@example.com",
            "AGENT_NAME":       "Yabby",
        },
        "external_required": {
            "RESEND_API_KEY":          "re_xxx",
            "CLOUDFLARE_TOKEN":        "cf_xxx",
            "CLOUDFLARE_TUNNEL_TOKEN": "cf_tunnel_xxx",
            "TAILSCALE_API_KEY":       "tskey_xxx",
            "TELEGRAM_BOT_TOKEN":      "123:abc",
            "TELEGRAM_USER_ID":        "12345",
        },
        "external_optional":  {},
        "internal_generated": {
            "OPENCLAW_GATEWAY_TOKEN":    None,
            "SEARXNG_SECRET":            None,
            "RADICALE_PASSWORD":         None,
            "RADICALE_HEALTH_PASSWORD":  None,
            "RESTIC_PASSWORD":           None,
            "GHOST_ADMIN_API_KEY":       None,
        },
    }


class TestSeedValidation:
    def test_minimal_valid(self, tmp_path):
        seed_path = tmp_path / "seed.json"
        seed_path.write_text(json.dumps(_minimal_valid_seed()))
        seed = wizard.load_seed(seed_path)
        wizard.validate_seed(seed)  # should not raise

    def test_missing_file(self, tmp_path):
        with pytest.raises(wizard.SeedError, match="not found"):
            wizard.load_seed(tmp_path / "nope.json")

    def test_invalid_json(self, tmp_path):
        p = tmp_path / "seed.json"
        p.write_text("{ this is not json")
        with pytest.raises(wizard.SeedError, match="not valid JSON"):
            wizard.load_seed(p)

    def test_wrong_version(self, tmp_path):
        seed = _minimal_valid_seed()
        seed["version"] = 999
        p = tmp_path / "seed.json"
        p.write_text(json.dumps(seed))
        with pytest.raises(wizard.SeedError, match="version"):
            wizard.validate_seed(wizard.load_seed(p))

    def test_missing_section(self, tmp_path):
        seed = _minimal_valid_seed()
        del seed["external_required"]
        p = tmp_path / "seed.json"
        p.write_text(json.dumps(seed))
        with pytest.raises(wizard.SeedError, match="external_required"):
            wizard.validate_seed(wizard.load_seed(p))

    def test_missing_required_config_field(self, tmp_path):
        seed = _minimal_valid_seed()
        seed["config"]["DOMAIN"] = ""
        p = tmp_path / "seed.json"
        p.write_text(json.dumps(seed))
        with pytest.raises(wizard.SeedError, match="DOMAIN"):
            wizard.validate_seed(wizard.load_seed(p))
