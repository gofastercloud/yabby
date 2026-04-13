#!/usr/bin/env python3
"""yabby setup wizard.

Interactive Rich TUI that guides the user through the full yabby
setup: system checks, mlx-vlm + model, domain/email, DNS, SMTP, Telegram,
calendars, config generation, Tailscale, image digest pinning, macOS
defaults, dotfiles, stack start, and backup.

State is persisted to ~/.yabby/wizard-state.json so the wizard
can resume after interruption.
"""

from __future__ import annotations

import base64
import json
import os
import platform
import re
import secrets
import shlex
import shutil
import subprocess
import sys
import textwrap
import threading
import time
import unicodedata
from pathlib import Path
from typing import Any

import httpx


# ---------------------------------------------------------------------------
# Small text helpers
# ---------------------------------------------------------------------------

def slugify_email(name: str) -> str:
    """Derive an email-safe local-part from a human agent name.

    - ASCII-folds Unicode (``Déclau`` → ``declau``)
    - Lower-cases
    - Collapses runs of non-alphanumeric characters to a single underscore
    - Trims leading/trailing underscores
    - Falls back to ``assistant`` if the result would be empty

    Examples:
        Yabby             → yabby
        Mac Mini          → mac_mini
        C-3PO             → c_3po
        Jean-Luc Picard   → jean_luc_picard
        Bob 2.0           → bob_2_0
        Déclau            → declau
    """
    s = unicodedata.normalize("NFKD", name or "")
    s = "".join(c for c in s if not unicodedata.combining(c))
    s = s.lower()
    s = re.sub(r"[^a-z0-9]+", "_", s)
    s = s.strip("_")
    return s or "assistant"

# ---------------------------------------------------------------------------
# Dependency guard — give a useful error before Rich is loaded
# ---------------------------------------------------------------------------
try:
    import httpx
    import rich
    from rich.columns import Columns
    from rich.console import Console
    from rich.panel import Panel
    from rich.progress import (
        BarColumn,
        Progress,
        SpinnerColumn,
        TaskProgressColumn,
        TextColumn,
        TimeElapsedColumn,
    )
    from rich.prompt import Confirm, Prompt
    from rich.table import Table
    from rich.text import Text
except ImportError as exc:  # pragma: no cover
    print(
        f"Missing dependency: {exc}\n"
        "Run:  uv sync\n"
        "Then: uv run scripts/wizard.py"
    )
    sys.exit(1)

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
SCRIPT_DIR = Path(__file__).parent.resolve()
PROJECT_DIR = SCRIPT_DIR.parent
CONFIG_DIR = Path.home() / ".yabby"
STATE_FILE = CONFIG_DIR / "wizard-state.json"
CONFIG_FILE = CONFIG_DIR / "config"
ENV_FILE = CONFIG_DIR / ".env"
OPENCLAW_JSON = PROJECT_DIR / "openclaw" / "openclaw.json"
DOCKER_COMPOSE = PROJECT_DIR / "docker-compose.yml"

console = Console()

# ---------------------------------------------------------------------------
# State management
# ---------------------------------------------------------------------------

def load_state() -> dict[str, Any]:
    if STATE_FILE.exists():
        try:
            return json.loads(STATE_FILE.read_text())
        except Exception:
            pass
    return {"completed_steps": [], "data": {}}


def save_state(state: dict[str, Any]) -> None:
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    STATE_FILE.write_text(json.dumps(state, indent=2))


def mark_complete(state: dict[str, Any], step: int) -> None:
    if step not in state["completed_steps"]:
        state["completed_steps"].append(step)
    save_state(state)


def is_complete(state: dict[str, Any], step: int) -> bool:
    return step in state["completed_steps"]


# ---------------------------------------------------------------------------
# Secrets helpers — ~/.yabby/secrets.env (mode 0600)
# ---------------------------------------------------------------------------
#
# We migrated off macOS Keychain because launchd jobs on a headless Mac Mini
# cannot unlock it (errSecInteractionNotAllowed). Encryption at rest is
# delegated to FileVault, which install.sh hard-requires.
#
# File format: a bash-sourceable env file. Values are wrapped in single
# quotes with embedded single quotes escaped POSIX-style ('\''), so the file
# can be loaded with `set -a; source secrets.env; set +a` from any script.
#
# All writes are atomic (.tmp + rename) under umask 077 with explicit chmod
# 0600 on the temp file to handle the case where the destination already
# exists with looser perms.

SECRETS_FILE = CONFIG_DIR / "secrets.env"

# ---------------------------------------------------------------------------
# Non-interactive / seed-file mode — module-level flags
# ---------------------------------------------------------------------------
#
# The wizard supports a fully non-interactive path driven by a JSON seed
# file (see scripts/wizard.py --seed PATH and docs/seed-file.md). When
# NON_INTERACTIVE is True, the prompt/confirm/wait_for_enter helpers read
# from NI_ANSWERS / NI_CONFIRMS / SEED instead of blocking on stdin. If a
# required value is missing, the wizard fails hard rather than silently
# defaulting. See the seed-file section further down for the parser and
# validator, and the `main()` wiring for where --seed is consumed.

NON_INTERACTIVE: bool = False
DRY_RUN: bool = False
FORCE: bool = False
GENERATE_MISSING: bool = True
SEED: dict[str, Any] | None = None
# Runtime counters — populated during a non-interactive run so the final
# summary line can report them. Reset when --seed is consumed.
NI_GENERATED_SECRETS: list[str] = []
NI_SKIPPED_OPTIONAL: list[str] = []

# Label→answer lookup tables used by the prompt/confirm wrappers. These are
# populated at the start of a non-interactive run by _ni_prime_answers()
# from the parsed seed + current secrets.env + state. Keys are substrings
# matched against the prompt label; first hit wins, so order them from
# most-specific to least-specific if you ever add overlapping entries.
NI_ANSWERS: dict[str, Any] = {}
NI_CONFIRMS: dict[str, bool] = {}


def _shell_escape(value: str) -> str:
    """Escape a value for use as the RHS of KEY=... in a file that is
    consumed by TWO parsers:

    1. ``set -a; source secrets.env; set +a`` (bash shell)
    2. Docker Compose's ``env_file:`` directive

    The previous implementation used POSIX single-quoting with the
    ``'val'\\''ue'`` apostrophe-escape trick, which is valid bash but
    Docker Compose's env_file parser rejects it with "unexpected character
    in variable name". Discovered during the v0.7.2 dress rehearsal when
    the LLM-generated blog title "Yabby's Ghost in the Machine" contained
    an apostrophe.

    Double-quoting with backslash escaping is understood by BOTH consumers:
    - bash: interprets ``\\``, ``\\"``, ``\\$``, ``\\``` inside "..."
    - docker compose: strips the outer ``"`` and treats the value literally
      (it does NOT interpret backslash escapes, but since we only escape
      characters that are not normally special inside env values, the
      result is identical)

    Values that contain no special characters are returned unquoted for
    cleanliness.
    """
    if not any(c in value for c in ' \t#"\'\\\n$`'):
        return value
    escaped = (value
               .replace("\\", "\\\\")
               .replace('"', '\\"')
               .replace("$", "\\$")
               .replace("`", "\\`"))
    return f'"{escaped}"'


def _unescape_single_quoted(rhs: str) -> str:
    """Reverse of the legacy POSIX single-quote escape (pre-v0.7.2).
    Kept for backwards compatibility: if a secrets.env from a prior
    install uses the old ``'val'\\''ue'`` form, this can still parse it.
    The new ``_shell_escape`` writes double-quoted values instead."""
    inner = rhs[1:-1]
    return inner.replace("'\\''", "'")


def _read_secrets_file() -> dict[str, str]:
    """Parse existing secrets.env into a dict. Tolerates missing file,
    blank lines, and `# comment` lines. Supports single-quoted values
    (our canonical form) and bare values."""
    if not SECRETS_FILE.exists():
        return {}
    result: dict[str, str] = {}
    text = SECRETS_FILE.read_text(encoding="utf-8")
    lines = text.split("\n")
    i = 0
    while i < len(lines):
        line = lines[i]
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            i += 1
            continue
        if "=" not in line:
            i += 1
            continue
        key, _, rhs = line.partition("=")
        key = key.strip()
        if not key:
            i += 1
            continue
        # Double-quoted value (v0.7.2+ canonical form from _shell_escape).
        if rhs.startswith('"'):
            buf = rhs
            while True:
                # Check if the double-quoted string is complete: an unescaped
                # closing `"` at the end of the buffer.
                inner = buf[1:]  # strip opening "
                # Walk the string looking for an unescaped closing quote.
                j = 0
                closed = False
                while j < len(inner):
                    if inner[j] == '\\' and j + 1 < len(inner):
                        j += 2  # skip escaped char
                    elif inner[j] == '"':
                        closed = True
                        break
                    else:
                        j += 1
                if closed:
                    break
                i += 1
                if i >= len(lines):
                    break
                buf = buf + "\n" + lines[i]
            # Extract the content between the outer quotes and unescape.
            inner = buf[1:]
            end_idx = 0
            while end_idx < len(inner):
                if inner[end_idx] == '\\' and end_idx + 1 < len(inner):
                    end_idx += 2
                elif inner[end_idx] == '"':
                    break
                else:
                    end_idx += 1
            val = inner[:end_idx]
            val = (val
                   .replace("\\`", "`")
                   .replace("\\$", "$")
                   .replace('\\"', '"')
                   .replace("\\\\", "\\"))
            result[key] = val
            i += 1
            continue
        # Legacy single-quoted value (pre-v0.7.2 form from old _shell_escape).
        # Multi-line single-quoted value: keep slurping lines until we
        # find the closing single quote (that is not escaped via '\'').
        if rhs.startswith("'"):
            # Find the matching close-quote across lines.
            buf = rhs
            while True:
                # A complete single-quoted value ends with a `'` that is
                # NOT followed/preceded by the `\''` escape sequence. The
                # simplest correct check: count unescaped quotes. Since
                # _shell_escape only ever produces `'\''` for embedded
                # quotes, we can replace those tokens with a placeholder
                # before counting.
                placeholder = buf.replace("'\\''", "\x00")
                # After placeholder substitution, the value is a single
                # `'...'` block iff there are exactly two quotes and they
                # bookend the string.
                if (
                    len(placeholder) >= 2
                    and placeholder[0] == "'"
                    and placeholder[-1] == "'"
                    and placeholder.count("'") == 2
                ):
                    break
                i += 1
                if i >= len(lines):
                    break
                buf = buf + "\n" + lines[i]
            if buf.startswith("'") and buf.endswith("'") and len(buf) >= 2:
                result[key] = _unescape_single_quoted(buf)
            i += 1
            continue
        # Bare value (legacy / hand-edited).
        result[key] = rhs.strip()
        i += 1
    return result


def _write_secrets_file(entries: dict[str, str]) -> None:
    """Atomically rewrite secrets.env from a dict.
    Creates parent dir, uses umask 077, and ensures mode 0600 on the
    final file. Atomic via tmp + rename within the same directory."""
    SECRETS_FILE.parent.mkdir(parents=True, exist_ok=True)
    tmp = SECRETS_FILE.parent / (SECRETS_FILE.name + ".tmp")
    old_umask = os.umask(0o077)
    try:
        body_lines = [
            "# yabby secrets — managed by scripts/wizard.py",
            "# File mode MUST remain 0600. FileVault provides at-rest encryption.",
            "# Source from bash with: set -a; source secrets.env; set +a",
            "",
        ]
        for key in sorted(entries.keys()):
            body_lines.append(f"{key}={_shell_escape(entries[key])}")
        tmp.write_text("\n".join(body_lines) + "\n", encoding="utf-8")
        tmp.chmod(0o600)
        tmp.replace(SECRETS_FILE)
    finally:
        os.umask(old_umask)


def store_secret(key: str, value: str) -> None:
    """Idempotently write a secret to ~/.yabby/secrets.env."""
    entries = _read_secrets_file()
    entries[key] = value
    _write_secrets_file(entries)


def get_secret(key: str) -> str:
    """Read a secret from ~/.yabby/secrets.env. '' if missing."""
    return _read_secrets_file().get(key, "")


def delete_secret(key: str) -> None:
    """Remove a secret from secrets.env (no-op if absent)."""
    entries = _read_secrets_file()
    if key in entries:
        entries.pop(key)
        _write_secrets_file(entries)


def secret_exists(key: str) -> bool:
    return key in _read_secrets_file()


# ---------------------------------------------------------------------------
# Seed file — parser, validator, generators (non-interactive mode)
# ---------------------------------------------------------------------------
#
# Format spec and examples in docs/seed-file.md. This block is deliberately
# self-contained so it can be unit-tested in isolation. The only allowed
# side effect is reading the seed file; validation returns structured
# errors and generation produces fresh random values.

SEED_SCHEMA_VERSION = 1

# The canonical list of known fields. Values in `config` are required and
# land in state["data"] + .env. `external_required` are secrets the wizard
# cannot mint — they must be non-null and non-empty. `external_optional`
# may be null (step is skipped). `internal_generated` may be null — in
# that case the wizard mints the value itself, unless --generate-missing
# is False, in which case we fail hard.
SEED_FIELDS_CONFIG_REQUIRED = ("DOMAIN", "OWNER_EMAIL", "ASSISTANT_EMAIL", "AGENT_NAME")
SEED_FIELDS_CONFIG_OPTIONAL = ("MLX_MODEL_ID", "BACKUP_DEST")
SEED_FIELDS_EXTERNAL_REQUIRED = (
    "RESEND_API_KEY",
    "CLOUDFLARE_TOKEN",
    "CLOUDFLARE_TUNNEL_TOKEN",
    "TAILSCALE_API_KEY",
    "TELEGRAM_BOT_TOKEN",
    "TELEGRAM_USER_ID",
)
SEED_FIELDS_EXTERNAL_OPTIONAL = (
    "ICAL_ICLOUD",
    "ICAL_GOOGLE",
    "ICAL_M365",
    "GHOST_URL",
    "GHOST_BLOG_TITLE",
    "GHOST_BLOG_DESCRIPTION",
    "GHOST_BLOG_MODE",  # "auto" / "manual" / "default" — see _ni_prime_answers
)
SEED_FIELDS_INTERNAL_GENERATED = (
    "OPENCLAW_GATEWAY_TOKEN",
    "SEARXNG_SECRET",
    "RADICALE_PASSWORD",
    "RADICALE_HEALTH_PASSWORD",
    "RESTIC_PASSWORD",
    "GHOST_ADMIN_API_KEY",
)

# Default MLX models — dual-model architecture (v0.8.0).
# Tool model: high tool-calling accuracy (86%), handles agent cron turns.
# Reasoning model: better at long-form generation (blog, digest, wiki).
DEFAULT_MLX_TOOL_MODEL = "mlx-community/Qwen3-8B-4bit"
DEFAULT_MLX_REASON_MODEL = "mlx-community/Qwen3.5-9B-4bit"
# Legacy single-model default (for backward compat with seed files)
DEFAULT_MLX_MODEL_ID = DEFAULT_MLX_TOOL_MODEL


class SeedError(Exception):
    """Raised when the seed file is missing, malformed, or incomplete.

    The non-interactive path never falls back to prompting; any seed
    problem is fatal and surfaces with a clear message naming the field.
    """


def load_seed(path: Path) -> dict[str, Any]:
    """Parse a seed JSON file, with explicit errors for common mistakes.

    Returns the parsed dict. Does not validate semantics yet — call
    validate_seed() next. Kept separate so callers can inspect the raw
    structure (e.g. `--dry-run` prints a summary of what was loaded).
    """
    if not path.exists():
        raise SeedError(f"Seed file not found: {path}")
    try:
        with path.open("r", encoding="utf-8") as fh:
            data = json.load(fh)
    except json.JSONDecodeError as exc:
        raise SeedError(f"Seed file {path} is not valid JSON: {exc}") from exc
    if not isinstance(data, dict):
        raise SeedError(f"Seed file {path} must contain a JSON object at the top level")
    return data


def validate_seed(seed: dict[str, Any]) -> None:
    """Enforce the schema documented in docs/seed-file.md.

    Raises SeedError with a list of every problem found (not just the
    first) so the user gets one complete report per run. Shape checks on
    tokens are deliberately loose — the wizard's existing API validators
    (verify_telegram_token, verify_resend_key, verify_cloudflare_token)
    do the real work. These checks only catch the "obviously wrong" cases.
    """
    errors: list[str] = []

    version = seed.get("version")
    if version != SEED_SCHEMA_VERSION:
        errors.append(
            f"seed.version must be {SEED_SCHEMA_VERSION} (got {version!r}). "
            f"Check docs/seed-file.md for the current schema."
        )

    for section in ("config", "external_required", "external_optional", "internal_generated"):
        if section not in seed:
            errors.append(f"seed.{section} missing (required top-level section)")
        elif not isinstance(seed[section], dict):
            errors.append(f"seed.{section} must be a JSON object")

    if errors:
        raise SeedError("Seed validation failed:\n  - " + "\n  - ".join(errors))

    config = seed["config"]
    for key in SEED_FIELDS_CONFIG_REQUIRED:
        v = config.get(key)
        if v is None or (isinstance(v, str) and not v.strip()):
            errors.append(f"seed.config.{key} is required and must be a non-empty string")

    ext_req = seed["external_required"]
    for key in SEED_FIELDS_EXTERNAL_REQUIRED:
        v = ext_req.get(key)
        if v is None or (isinstance(v, str) and not v.strip()):
            errors.append(
                f"seed.external_required.{key} is required and must be non-null / non-empty. "
                f"The wizard cannot mint this — provide it from the relevant provider's dashboard."
            )

    # Shape checks where we can be confident without calling out to the API.
    tg_token = ext_req.get("TELEGRAM_BOT_TOKEN") or ""
    if tg_token and not re.fullmatch(r"\d+:[A-Za-z0-9_-]+", tg_token):
        errors.append(
            "seed.external_required.TELEGRAM_BOT_TOKEN does not match the "
            "expected BotFather shape NNNNNN:AAA... — check you copied it in full."
        )
    tg_uid = ext_req.get("TELEGRAM_USER_ID") or ""
    if tg_uid and not str(tg_uid).lstrip("-").isdigit():
        errors.append(
            "seed.external_required.TELEGRAM_USER_ID must be numeric "
            "(your Telegram user ID, as reported by @userinfobot)."
        )
    owner_email = config.get("OWNER_EMAIL") or ""
    if owner_email and "@" not in owner_email:
        errors.append("seed.config.OWNER_EMAIL must be a valid email address")
    assistant_email = config.get("ASSISTANT_EMAIL") or ""
    if assistant_email and "@" not in assistant_email:
        errors.append("seed.config.ASSISTANT_EMAIL must be a valid email address")

    # internal_generated: each field must be present (may be null). Any
    # non-null value is accepted verbatim so existing installs can carry
    # their secrets across a rebuild.
    gen = seed["internal_generated"]
    for key in SEED_FIELDS_INTERNAL_GENERATED:
        if key not in gen:
            errors.append(
                f"seed.internal_generated.{key} missing — set to null if you "
                f"want the wizard to generate it, or provide an existing value."
            )

    if errors:
        raise SeedError("Seed validation failed:\n  - " + "\n  - ".join(errors))


# ── Generators for internal_generated fields ─────────────────────────────────
#
# Every generator returns the exact string that will land in secrets.env.
# Entropy sources: `secrets.token_hex` / `secrets.token_urlsafe` from the
# stdlib — these wrap os.urandom which is what `openssl rand` ultimately
# uses. Keeping everything in Python avoids a subprocess fork per secret.

def _gen_hex(byte_count: int) -> str:
    """Random hex string. 32 bytes → 64 hex chars, matches `openssl rand -hex 32`."""
    return secrets.token_hex(byte_count)


def _gen_base64(byte_count: int, url_safe: bool = False) -> str:
    """Random base64. `secrets.token_urlsafe` strips `=` naturally; the
    plain base64 path is only used where we want the full charset."""
    if url_safe:
        return secrets.token_urlsafe(byte_count)
    return base64.b64encode(secrets.token_bytes(byte_count)).decode()


def _gen_password(bytes_of_entropy: int = 24) -> str:
    """URL-safe password — strips `+/=` automatically via token_urlsafe.
    Used for RADICALE_PASSWORD / RADICALE_HEALTH_PASSWORD."""
    return secrets.token_urlsafe(bytes_of_entropy)


def generate_internal_secret(key: str) -> str:
    """Produce a fresh value for a given internal_generated field.

    Called per-field so the log line can name what was generated. Keys
    correspond 1:1 to SEED_FIELDS_INTERNAL_GENERATED. GHOST_ADMIN_API_KEY
    deliberately raises: Ghost mints its own admin keys on first boot and
    the existing scripts/ghost-setup.sh handles persisting it. The seed
    flow must leave that field null and let the blog step populate it.
    """
    if key == "OPENCLAW_GATEWAY_TOKEN":
        return _gen_hex(32)
    if key == "SEARXNG_SECRET":
        return _gen_hex(32)
    if key == "RADICALE_PASSWORD":
        return _gen_password(24)
    if key == "RADICALE_HEALTH_PASSWORD":
        return _gen_password(24)
    if key == "RESTIC_PASSWORD":
        return _gen_password(32)
    if key == "GHOST_ADMIN_API_KEY":
        raise SeedError(
            "GHOST_ADMIN_API_KEY cannot be generated by the wizard — Ghost "
            "mints its own admin API keys on first boot. Leave this field "
            "null in the seed and let step_blog_setup populate it."
        )
    raise SeedError(f"Unknown internal_generated field: {key}")


def apply_seed_secrets(seed: dict[str, Any]) -> None:
    """Merge seed values into secrets.env, generating internal values as needed.

    Called once, up front, before any step runs. Every external_required
    key is copied verbatim. Each internal_generated key is honoured if
    non-null; if null and GENERATE_MISSING is True, a fresh value is
    minted and logged to NI_GENERATED_SECRETS. If null and GENERATE_MISSING
    is False, we raise.

    The function is idempotent against its own output — re-running it
    with the same seed produces the same secrets.env content (except for
    regenerated internal fields that were null, which get fresh values).
    """
    if DRY_RUN:
        console.print("[dim]--dry-run: skipping secrets.env write[/dim]")
        return

    ext = seed["external_required"]
    for key in SEED_FIELDS_EXTERNAL_REQUIRED:
        store_secret(key, str(ext[key]))

    ext_opt = seed["external_optional"]
    for key in SEED_FIELDS_EXTERNAL_OPTIONAL:
        v = ext_opt.get(key)
        if v is None or (isinstance(v, str) and not v.strip()):
            NI_SKIPPED_OPTIONAL.append(key)
            continue
        store_secret(key, str(v))

    gen = seed["internal_generated"]
    for key in SEED_FIELDS_INTERNAL_GENERATED:
        v = gen.get(key)
        if v is not None and not (isinstance(v, str) and not v.strip()):
            # Seed provided an explicit value — honour it verbatim so
            # existing installs can survive a rebuild.
            store_secret(key, str(v))
            continue
        if key == "GHOST_ADMIN_API_KEY":
            # Ghost mints its own; leave null and let the blog step handle it.
            continue
        if not GENERATE_MISSING:
            raise SeedError(
                f"seed.internal_generated.{key} is null and --generate-missing "
                f"is disabled. Either provide a value or pass --generate-missing."
            )
        new_value = generate_internal_secret(key)
        store_secret(key, new_value)
        NI_GENERATED_SECRETS.append(key)


def seed_config_to_state(seed: dict[str, Any], state: dict[str, Any]) -> None:
    """Copy seed.config values into state["data"] using the wizard's key names.

    The wizard's step_* functions read from state["data"] first (so the
    resume path works). Priming it from the seed up front means each step
    sees the right values without needing to understand the seed format.
    MLX_MODEL_ID defaults to DEFAULT_MLX_MODEL_ID if the seed omits it.
    """
    cfg = seed["config"]
    state["data"]["domain"] = cfg["DOMAIN"]
    state["data"]["owner_email"] = cfg["OWNER_EMAIL"]
    state["data"]["assistant_email"] = cfg["ASSISTANT_EMAIL"]
    state["data"]["agent_name"] = cfg["AGENT_NAME"]
    state["data"]["mlx_model_id"] = cfg.get("MLX_MODEL_ID") or DEFAULT_MLX_MODEL_ID
    state["data"]["model_tag"] = state["data"]["mlx_model_id"]
    backup_dest = cfg.get("BACKUP_DEST")
    if backup_dest:
        state["data"]["backup_dest"] = backup_dest


# ---------------------------------------------------------------------------
# Browser / subprocess helpers
# ---------------------------------------------------------------------------

def open_browser(url: str) -> None:
    subprocess.run(["open", url], check=False)


def run(cmd: list[str], **kwargs) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, **kwargs)


def run_output(cmd: list[str]) -> str:
    result = subprocess.run(cmd, capture_output=True, text=True)
    return result.stdout.strip()


def run_ok(cmd: list[str]) -> bool:
    result = subprocess.run(cmd, capture_output=True)
    return result.returncode == 0


# ---------------------------------------------------------------------------
# Remote execution — Mini over SSH + tmux
# ---------------------------------------------------------------------------

# Set by install.sh before exec'ing this script. All remote operations fail
# fast if these are missing (checked in main()) — unless LOCAL_MODE is set, in
# which case every remote_* call runs as a local bash subprocess.
MINI_FQDN   = os.environ.get("YABBY_MINI_FQDN", "")
MINI_USER   = os.environ.get("YABBY_MINI_USER", "")
SSH_KEY_PATH = os.environ.get("YABBY_SSH_KEY",
               str(Path.home() / ".ssh" / "yabby"))
TMUX_SESSION = "yabby"

# Local mode: wizard runs directly on the target Mini instead of driving it
# over SSH from an admin MacBook. Toggled via --local or when MINI_FQDN is
# empty/"local"/"localhost". Used by the dress-rehearsal flow where we reset
# the Mini and rebuild from a seed file without leaving the Mini itself.
LOCAL_MODE: bool = False


def _ssh_base() -> list[str]:
    return [
        "ssh",
        "-i", SSH_KEY_PATH,
        "-o", "BatchMode=yes",
        "-o", "StrictHostKeyChecking=accept-new",
        "-o", "ConnectTimeout=15",
        f"{MINI_USER}@{MINI_FQDN}",
    ]


def remote_run(cmd: str, *, check: bool = False) -> subprocess.CompletedProcess:
    """Run a shell command on the Mini (or locally when LOCAL_MODE is set)."""
    if LOCAL_MODE:
        return subprocess.run(["bash", "-c", cmd], check=check)
    return subprocess.run(_ssh_base() + [cmd], check=check)


def remote_output(cmd: str) -> str:
    """Run cmd on Mini (or locally), return stdout stripped."""
    if LOCAL_MODE:
        r = subprocess.run(["bash", "-c", cmd], capture_output=True, text=True)
        return r.stdout.strip()
    r = subprocess.run(_ssh_base() + [cmd], capture_output=True, text=True)
    return r.stdout.strip()


def remote_ok(cmd: str) -> bool:
    """Return True if cmd exits 0 on Mini (or locally)."""
    if LOCAL_MODE:
        return subprocess.run(["bash", "-c", cmd], capture_output=True).returncode == 0
    return subprocess.run(_ssh_base() + [cmd], capture_output=True).returncode == 0


def remote_upload(local: Path, remote_path: str, *, delete: bool = False) -> None:
    """rsync local file/directory to Mini (or locally copy in LOCAL_MODE)."""
    src = str(local) + ("/" if local.is_dir() else "")
    if LOCAL_MODE:
        # Expand ~ in the "remote" path since it's actually a local path.
        dest = os.path.expanduser(remote_path)
        Path(dest).parent.mkdir(parents=True, exist_ok=True)
        cmd = ["rsync", "-az", "--checksum"]
        if delete:
            cmd.append("--delete")
        cmd += [src, dest]
        subprocess.run(cmd, check=True)
        return
    cmd = [
        "rsync", "-az", "--checksum",
        "-e", f"ssh -i {SSH_KEY_PATH} -o BatchMode=yes -o StrictHostKeyChecking=accept-new",
    ]
    if delete:
        cmd.append("--delete")
    cmd += [src, f"{MINI_USER}@{MINI_FQDN}:{remote_path}"]
    subprocess.run(cmd, check=True)


_REMOTE_HOME: str | None = None


def _remote_home() -> str:
    """Resolve remote $HOME once per wizard session.

    Needed because shlex.quote() wraps paths in single quotes, which
    suppresses bash tilde expansion. Any remote path starting with '~'
    must be resolved to an absolute path BEFORE being shlex-quoted.
    """
    global _REMOTE_HOME
    if _REMOTE_HOME is None:
        home = remote_output('printf %s "$HOME"').strip()
        if not home:
            raise RuntimeError(
                "Could not resolve remote $HOME via ssh — refusing to write "
                "files to ambiguous paths."
            )
        _REMOTE_HOME = home
    return _REMOTE_HOME


def _resolve_remote_path(path: str) -> str:
    """Expand leading ~ on the remote side so shlex.quote doesn't mask it."""
    if path == "~":
        return _remote_home()
    if path.startswith("~/"):
        return f"{_remote_home()}/{path[2:]}"
    return path


def remote_write_file(remote_path: str, content: str, sudo: bool = False) -> None:
    """Write content to a file on Mini. Use sudo=True for privileged paths."""
    import base64
    resolved = _resolve_remote_path(remote_path)
    b64 = base64.b64encode(content.encode()).decode()
    tee = f"sudo tee {shlex.quote(resolved)} > /dev/null" if sudo else f"tee {shlex.quote(resolved)} > /dev/null"
    remote_run(f"echo {shlex.quote(b64)} | base64 -d | {tee}", check=True)


def store_remote_secret(key: str, value: str) -> None:
    """No-op. Historical: this used to mirror secrets into the Mac Keychain
    via `security add-generic-password`, but Keychain was explicitly rejected
    as a secret store (see CLAUDE.md + SECURITY.md) because launchd jobs
    can't reliably unlock it in a headless session. Every caller of this
    function also writes the same key/value to ~/.yabby/secrets.env or
    ~/.yabby/.env via store_secret/append_env, which IS where the rest
    of the stack (start.sh, backup.sh, health-check.sh, the gateway config
    renderer) actually reads from. The Keychain write was additionally
    broken in non-interactive / headless contexts: the macOS Security API
    returns errSecInteractionNotAllowed (exit 36) when the default keychain
    is locked and no user is there to unlock it.

    Kept as a no-op (rather than removed) so that all the existing call
    sites stay untouched — they still correctly write to secrets.env via
    their paired store_secret/append_env calls."""
    _ = (key, value)  # silence unused-arg warnings in tooling


def ensure_tmux_session() -> None:
    """Create the yabby tmux session on Mini if it doesn't exist."""
    remote_run(f"tmux new-session -d -s {TMUX_SESSION} 2>/dev/null || true")


def tmux_run_job(window: str, cmd: str) -> int:
    """
    Run cmd in a named tmux window on the Mini.
    Streams output live to the local terminal. Returns exit code.
    Uses PIPESTATUS so the exit code reflects the actual command, not tee.
    """
    ensure_tmux_session()
    log_file   = f"/tmp/od-{window}.log"
    exit_file  = f"/tmp/od-{window}.exit"
    script_file = f"/tmp/od-{window}.sh"

    # Quote file paths inside the script template to prevent word-splitting
    # if a window name ever contains spaces (currently they don't, but
    # defence-in-depth against a future caller). cmd is NOT quoted here
    # because it's already a pre-composed shell command string from the
    # caller; quoting it would break pipelines and redirections.
    script_content = textwrap.dedent(f"""\
        #!/bin/bash
        {cmd} 2>&1 | tee {shlex.quote(log_file)}
        echo ${{PIPESTATUS[0]}} > {shlex.quote(exit_file)}
    """)
    remote_write_file(script_file, script_content)
    # Quote everything that crosses the ssh shell boundary. window is
    # always a literal at every current call site but the pattern is
    # fragile — keep it shlex-safe so a future caller doesn't blow it up.
    remote_run(
        f"tmux kill-window -t {shlex.quote(f'{TMUX_SESSION}:{window}')} 2>/dev/null; "
        f"rm -f {shlex.quote(log_file)} {shlex.quote(exit_file)}"
    )
    remote_run(f"tmux new-window -t {TMUX_SESSION}: -n {shlex.quote(window)} "
               f"'bash {script_file}'")

    console.print(
        f"  [dim]Attach to watch: ssh {MINI_USER}@{MINI_FQDN} -t "
        f"'tmux attach -t {TMUX_SESSION}'[/dim]"
    )

    # Wait for log to appear, then tail it in a background thread.
    # LOCAL_MODE skips SSH and uses a local bash subprocess so the tail
    # streams directly from the filesystem on this machine.
    if LOCAL_MODE:
        tail_proc = subprocess.Popen(
            ["bash", "-c",
             f"until [ -f {shlex.quote(log_file)} ]; do sleep 0.2; done; "
             f"tail -n 9999 -F {shlex.quote(log_file)}"],
            stdin=subprocess.DEVNULL,
        )
    else:
        tail_proc = subprocess.Popen(
            _ssh_base() + [
                f"bash -c 'until [ -f {shlex.quote(log_file)} ]; do sleep 0.2; done; "
                f"tail -n 9999 -F {shlex.quote(log_file)}'"
            ],
            stdin=subprocess.DEVNULL,
        )

    try:
        while True:
            if LOCAL_MODE:
                r = subprocess.run(
                    ["bash", "-c", f"cat {shlex.quote(exit_file)} 2>/dev/null"],
                    capture_output=True, text=True,
                )
            else:
                r = subprocess.run(
                    _ssh_base() + [f"cat {exit_file} 2>/dev/null"],
                    capture_output=True, text=True,
                )
            if r.returncode == 0 and r.stdout.strip().isdigit():
                break
            time.sleep(2)
    finally:
        tail_proc.terminate()
        tail_proc.wait()

    return int(r.stdout.strip())


# ---------------------------------------------------------------------------
# API helpers
# ---------------------------------------------------------------------------

def verify_cloudflare_token(token: str) -> bool:
    """Probe a Cloudflare API token by trying the cheapest call any
    DNS-scoped token can serve: GET /zones?per_page=1.

    The previous implementation used GET /user/tokens/verify, which
    requires the token to have `User > User Details > Read` scope. yabby's
    deep-link create-token flow only requests `Zone > Zone > Read` and
    `Zone > DNS > Edit` (the minimum needed for the wizard's actual job),
    so /user/tokens/verify returns 'Invalid API Token' on every freshly-
    minted token even though the token works perfectly for the wizard's
    real DNS work. Discovered during the v0.7.2 dress rehearsal.

    GET /zones?per_page=1 succeeds for any token with Zone:Read scope
    (which we already require) and returns a list (possibly empty) of
    zones the token can see. We treat HTTP 200 + success=true as a
    valid token, regardless of whether the result list is empty.
    """
    try:
        resp = httpx.get(
            "https://api.cloudflare.com/client/v4/zones",
            headers={"Authorization": f"Bearer {token}"},
            params={"per_page": 1},
            timeout=10,
        )
        data = resp.json()
        return resp.status_code == 200 and data.get("success", False)
    except Exception:
        return False


def get_cloudflare_zone_id(token: str, domain: str) -> str | None:
    try:
        resp = httpx.get(
            "https://api.cloudflare.com/client/v4/zones",
            headers={"Authorization": f"Bearer {token}"},
            params={"name": domain},
            timeout=10,
        )
        data = resp.json()
        if resp.status_code == 200 and data.get("success") and data.get("result"):
            return data["result"][0]["id"]
    except Exception:
        pass
    return None


def add_cloudflare_dns_record(
    token: str,
    zone_id: str,
    record_type: str,
    name: str,
    content: str,
    ttl: int = 300,
    priority: int | None = None,
) -> bool:
    payload: dict[str, Any] = {
        "type": record_type,
        "name": name,
        "content": content,
        "ttl": ttl,
        "proxied": False,
    }
    if priority is not None:
        payload["priority"] = priority
    try:
        resp = httpx.post(
            f"https://api.cloudflare.com/client/v4/zones/{zone_id}/dns_records",
            headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
            json=payload,
            timeout=10,
        )
        data = resp.json()
        return resp.status_code in (200, 201) and data.get("success", False)
    except Exception:
        return False


def verify_telegram_token(token: str) -> dict | None:
    try:
        resp = httpx.get(
            f"https://api.telegram.org/bot{token}/getMe",
            timeout=10,
        )
        data = resp.json()
        if resp.status_code == 200 and data.get("ok"):
            return data.get("result")
    except Exception:
        pass
    return None


def verify_resend_key(key: str) -> bool:
    try:
        resp = httpx.get(
            "https://api.resend.com/domains",
            headers={"Authorization": f"Bearer {key}"},
            timeout=10,
        )
        return resp.status_code == 200
    except Exception:
        return False


def _enable_resend_receiving(api_key: str, domain_id: str) -> None:
    """Enable receiving on a Resend domain via PATCH."""
    try:
        resp = httpx.patch(
            f"https://api.resend.com/domains/{domain_id}",
            headers={
                "Authorization": f"Bearer {api_key}",
                "Content-Type": "application/json",
            },
            json={"capabilities": {"receiving": "enabled"}},
            timeout=10,
        )
        if resp.status_code in (200, 204):
            console.print("[green]Resend receiving enabled for this domain.[/green]")
        else:
            console.print(
                f"[yellow]Could not enable Resend receiving (HTTP {resp.status_code}). "
                "Enable it manually in the Resend dashboard.[/yellow]"
            )
    except Exception as exc:
        console.print(f"[yellow]Could not enable Resend receiving: {exc}[/yellow]")


def _enable_resend_receiving_by_domain(api_key: str, domain_name: str) -> None:
    """Look up the domain_id by name and enable receiving."""
    try:
        resp = httpx.get(
            "https://api.resend.com/domains",
            headers={"Authorization": f"Bearer {api_key}"},
            timeout=10,
        )
        if resp.status_code != 200:
            return
        matching = [d for d in resp.json().get("data", []) if d.get("name") == domain_name]
        if matching and matching[0].get("id"):
            _enable_resend_receiving(api_key, matching[0]["id"])
    except Exception:
        pass


def check_mx_propagation(domain: str) -> list[str]:
    result = subprocess.run(
        ["dig", "+short", "MX", domain],
        capture_output=True,
        text=True,
        timeout=15,
    )
    lines = [l.strip() for l in result.stdout.strip().splitlines() if l.strip()]
    return lines


# ---------------------------------------------------------------------------
# Template substitution
# ---------------------------------------------------------------------------

def substitute_template(content: str, variables: dict[str, str]) -> str:
    for key, value in variables.items():
        content = content.replace(f"${{{key}}}", value)
    return content


# ---------------------------------------------------------------------------
# Volume detection
# ---------------------------------------------------------------------------

def detect_external_volumes() -> list[Path]:
    """Return a list of external APFS/HFS+ volumes under /Volumes."""
    volumes_dir = Path("/Volumes")
    if not volumes_dir.exists():
        return []

    system_volume = run_output(["diskutil", "info", "-plist", "/"])
    # Simple heuristic: skip Macintosh HD, Preboot, VM, Data, Recovery volumes
    skip_patterns = {"Macintosh HD", "Preboot", "VM", "Data", "Recovery", "Update"}

    results = []
    for vol in volumes_dir.iterdir():
        if not vol.is_dir():
            continue
        if any(pat.lower() in vol.name.lower() for pat in skip_patterns):
            continue
        if vol.name.startswith("."):
            continue
        results.append(vol)
    return sorted(results)


# ---------------------------------------------------------------------------
# Prompt helpers
# ---------------------------------------------------------------------------

def _ni_lookup(label: str) -> tuple[bool, Any]:
    """Find a non-interactive answer for a prompt label.

    Matches substrings in NI_ANSWERS against the label — first hit wins.
    Values may be either literal strings or zero-arg callables (for lazy
    lookups against secrets.env / state). Returns (found, value).
    """
    for needle, answer in NI_ANSWERS.items():
        if needle in label:
            if callable(answer):
                try:
                    return True, answer()
                except Exception as exc:
                    raise SeedError(
                        f"Non-interactive lookup failed for prompt {label!r}: {exc}"
                    ) from exc
            return True, answer
    return False, None


def _ni_confirm_lookup(label: str) -> tuple[bool, bool | None]:
    """Same as _ni_lookup but for yes/no confirmations."""
    for needle, answer in NI_CONFIRMS.items():
        if needle in label:
            return True, bool(answer)
    return False, None


def _seed_blog_mode_to_picker() -> str:
    """Translate the seed's optional GHOST_BLOG_MODE field into the
    `step_blog_setup` 3-way picker answer.

      "auto"     → "2"  (auto-generate via local Qwen3.5)
      "manual"   → "1"  (type them yourself; seed should also supply
                          GHOST_BLOG_TITLE / GHOST_BLOG_DESCRIPTION)
      "default"  → "3"  (use defaults — title=AGENT_NAME, no tagline)
      None / "" / unknown → "3"

    The seed file is the source of truth in non-interactive mode, but
    we also fall back to "manual" if the operator set GHOST_BLOG_TITLE
    explicitly without setting the mode — that's the obvious intent.
    """
    if SEED is None:
        return "3"
    mode = (SEED.get("external_optional", {}) or {}).get("GHOST_BLOG_MODE")
    if isinstance(mode, str):
        m = mode.strip().lower()
        if m == "auto":
            return "2"
        if m == "manual":
            return "1"
        if m == "default":
            return "3"
    # Implicit manual mode if a title was supplied without an explicit mode.
    title = (SEED.get("external_optional", {}) or {}).get("GHOST_BLOG_TITLE")
    if isinstance(title, str) and title.strip():
        return "1"
    return "3"


def prompt(label: str, default: str = "", password: bool = False) -> str:
    """Prompt the user, with optional default. Never echoes passwords.

    In non-interactive mode (NON_INTERACTIVE=True), consult NI_ANSWERS
    first; if the label matches, return that value without touching the
    terminal. If nothing matches and a default is provided, return the
    default. Otherwise raise SeedError so the caller gets a loud, named
    failure instead of blocking on stdin.
    """
    if NON_INTERACTIVE:
        found, value = _ni_lookup(label)
        if found:
            # None / empty answers are legitimate (optional iCal fields,
            # skip-volume-picker) — fall through to default handling so
            # the step's own "empty means skip" logic still fires.
            if value is None:
                value = ""
            if value == "" and default:
                return default
            return str(value)
        if default:
            return default
        raise SeedError(
            f"Non-interactive mode: no seed answer for prompt {label!r} "
            f"and no default. Add an entry to NI_ANSWERS or set a default."
        )

    if password:
        import getpass
        display = f"{label}"
        if default:
            display += f" [{'*' * min(len(default), 8)}...]"
        display += ": "
        value = getpass.getpass(display)
        return value if value else default
    return Prompt.ask(label, default=default, console=console)


def confirm(label: str, default: bool = True) -> bool:
    """Yes/no confirmation. In non-interactive mode: consult NI_CONFIRMS,
    else return the function's default — never prompt."""
    if NON_INTERACTIVE:
        found, value = _ni_confirm_lookup(label)
        if found:
            console.print(f"[dim][ni] confirm {label!r} → {value}[/dim]")
            return value
        console.print(f"[dim][ni] confirm {label!r} → default={default}[/dim]")
        return default
    return Confirm.ask(label, default=default, console=console)


def wait_for_enter(msg: str = "Press Enter to continue") -> None:
    """No-op in non-interactive mode; otherwise block until the user hits Enter."""
    if NON_INTERACTIVE:
        return
    Prompt.ask(f"\n[dim]{msg}[/dim]", default="", console=console)


# ---------------------------------------------------------------------------
# System info
# ---------------------------------------------------------------------------

def get_ram_gib() -> int:
    try:
        mem_bytes = int(run_output(["sysctl", "-n", "hw.memsize"]))
        return mem_bytes // 1073741824
    except Exception:
        return 0


def get_chip() -> str:
    try:
        chip = run_output(["sysctl", "-n", "machdep.cpu.brand_string"])
        if chip:
            return chip
    except Exception:
        pass
    try:
        out = run_output(["system_profiler", "SPHardwareDataType"])
        for line in out.splitlines():
            if "Chip:" in line:
                return line.split(":", 1)[1].strip()
    except Exception:
        pass
    return "unknown"


def get_free_disk_gib(path: Path = Path.home()) -> int:
    try:
        stat = shutil.disk_usage(path)
        return stat.free // 1073741824
    except Exception:
        return 0


def is_apple_silicon() -> bool:
    return platform.machine() == "arm64"


# Legacy MODEL_TABLE / detect_model() helpers (Ollama-era, pre-v0.4.0)
# were removed in v0.7.2. They were dead code — defined but never called
# from the wizard step graph. Current model selection is in
# step_mlx_model() (line ~1580) and DEFAULT_MLX_MODEL_ID (line ~349).


def mlx_server_running(port: int = 11435) -> bool:
    """Check whether mlx_vlm.server is responding on the given port."""
    result = subprocess.run(
        ["curl", "-sf", f"http://127.0.0.1:{port}/v1/models"],
        capture_output=True,
    )
    return result.returncode == 0


def _call_mlx_json(
    system: str,
    user: str,
    *,
    model: str,
    max_tokens: int = 400,
    temperature: float = 0.8,
    port: int = 11435,
) -> dict | None:
    """POST a chat-completion request to the local mlx-vlm.server and return
    a parsed JSON object extracted from the assistant reply.

    Returns None on any transport / parse failure — callers are expected to
    fall back gracefully. The extractor greps the first balanced top-level
    `{...}` block out of the assistant content so a model that wraps the
    JSON in prose or a code fence still works."""
    if not mlx_server_running(port=port):
        return None
    try:
        resp = httpx.post(
            f"http://127.0.0.1:{port}/v1/chat/completions",
            json={
                "model": model,
                "messages": [
                    {"role": "system", "content": system},
                    {"role": "user", "content": user},
                ],
                "max_tokens": max_tokens,
                "temperature": temperature,
            },
            timeout=180.0,
        )
        resp.raise_for_status()
        content = resp.json()["choices"][0]["message"]["content"]
    except Exception as exc:
        console.print(f"  [dim]mlx-vlm call failed: {exc}[/dim]")
        return None

    # Strip any ```json fences and find the outermost {...} block.
    import re as _re
    cleaned = _re.sub(r"```(?:json)?\s*", "", content).replace("```", "")
    # Non-greedy first object — good enough for our single-object responses.
    m = _re.search(r"\{.*\}", cleaned, _re.DOTALL)
    if not m:
        return None
    try:
        return json.loads(m.group(0))
    except Exception:
        return None


def generate_blog_title_tagline(
    agent_name: str,
    domain: str,
    *,
    model: str,
) -> tuple[str, str]:
    """Ask the local Qwen3.5 model for a blog title + tagline, with an
    accept/regenerate/edit loop. Falls back to manual entry after 3 bad
    JSON responses or 5 regenerate rounds."""
    system = (
        "You suggest creative, playful titles and one-line taglines for "
        "personal blogs. Respond ONLY with a strict JSON object of the "
        'form {"title": "...", "tagline": "..."}. No prose, no markdown, '
        "no code fences. Title: 2-5 words. Tagline: 6-14 words, no "
        "trailing period. Avoid clichés like 'Thoughts, stories and ideas'."
    )

    regenerate_rounds = 0
    parse_failures = 0
    while True:
        user = (
            f"Suggest a title and tagline for the personal blog of an AI "
            f"agent named {agent_name!r} running on the domain {domain!r}. "
            f"The tone should be witty, slightly cynical, curious, and a "
            f"little mysterious. Return ONLY JSON."
        )
        if regenerate_rounds:
            user += f" (Round {regenerate_rounds + 1} — propose something different from any earlier suggestion.)"

        console.print("  [dim]Asking the local model for a blog title + tagline (~10-30s)...[/dim]")
        parsed = _call_mlx_json(system, user, model=model)

        if not (parsed and isinstance(parsed, dict) and "title" in parsed and "tagline" in parsed):
            parse_failures += 1
            console.print("  [yellow]LLM response wasn't a valid JSON object with title + tagline.[/yellow]")
            if parse_failures >= 3:
                console.print("  [yellow]Falling back to manual entry.[/yellow]")
                t = prompt("Blog title", default=agent_name)
                d = prompt("Blog tagline", default="")
                return t, d
            continue

        title = str(parsed.get("title", "")).strip().strip("\"'")
        tagline = str(parsed.get("tagline", "")).strip().strip("\"'")
        if not title or not tagline:
            parse_failures += 1
            console.print("  [yellow]LLM returned an empty title or tagline.[/yellow]")
            if parse_failures >= 3:
                t = prompt("Blog title", default=agent_name)
                d = prompt("Blog tagline", default="")
                return t, d
            continue

        console.print()
        console.print(f"    [bold cyan]Title  :[/bold cyan] {title}")
        console.print(f"    [bold cyan]Tagline:[/bold cyan] {tagline}")
        console.print()
        choice = prompt("  [a]ccept / [r]egenerate / [e]dit manually", default="a").strip().lower()[:1]

        if choice == "e":
            title = prompt("Blog title", default=title)
            tagline = prompt("Blog tagline", default=tagline)
            return title, tagline
        if choice == "r":
            regenerate_rounds += 1
            if regenerate_rounds >= 5:
                console.print("  [yellow]Too many regenerate rounds — keeping the last suggestion.[/yellow]")
                return title, tagline
            continue
        # Default / "a" / anything else → accept.
        return title, tagline


# ---------------------------------------------------------------------------
# Docker image digest pinning
# ---------------------------------------------------------------------------

def get_image_digest(image: str) -> str | None:
    """Pull and inspect an image to get its sha256 digest."""
    result = subprocess.run(
        ["docker", "pull", image],
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        return None
    result = subprocess.run(
        ["docker", "inspect", "--format={{index .RepoDigests 0}}", image],
        capture_output=True,
        text=True,
    )
    if result.returncode == 0:
        digest_ref = result.stdout.strip()
        # digest_ref looks like: ghcr.io/foo/bar@sha256:abc...
        if "@" in digest_ref:
            return digest_ref.split("@", 1)[1]
    return None


def pin_docker_compose_image(compose_path: Path, image_ref: str, digest: str) -> None:
    """Replace a placeholder or old digest in docker-compose.yml with the real one."""
    content = compose_path.read_text()
    # Match lines like:   image: foo/bar:tag@sha256:placeholder
    # or just:            image: foo/bar:tag
    # Strip any existing @sha256:... and append the new digest.
    base_image = image_ref.split("@")[0]
    # Replace any existing reference to this base image (with or without digest)
    pattern = re.compile(
        r"(image:\s*" + re.escape(base_image) + r")(?:@sha256:[0-9a-f]+)?"
    )
    new_content = pattern.sub(r"\g<1>" + f"@{digest}", content)
    if new_content != content:
        compose_path.write_text(new_content)


# ---------------------------------------------------------------------------
# Tailscale helpers
# ---------------------------------------------------------------------------

def tailscale_connected() -> bool:
    result = subprocess.run(
        ["tailscale", "status", "--json"],
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        return False
    try:
        data = json.loads(result.stdout)
        return data.get("BackendState") == "Running"
    except Exception:
        return False


def tailscale_hostname() -> str:
    result = subprocess.run(
        ["tailscale", "status", "--json"],
        capture_output=True,
        text=True,
    )
    try:
        data = json.loads(result.stdout)
        return data.get("Self", {}).get("HostName", "")
    except Exception:
        return ""


def tailscale_ip() -> str:
    result = subprocess.run(
        ["tailscale", "ip", "-4"],
        capture_output=True,
        text=True,
    )
    return result.stdout.strip() if result.returncode == 0 else ""


def local_ip() -> str:
    result = subprocess.run(
        ["ipconfig", "getifaddr", "en0"],
        capture_output=True,
        text=True,
    )
    return result.stdout.strip() if result.returncode == 0 else ""


# ---------------------------------------------------------------------------
# Config file helpers
# ---------------------------------------------------------------------------

def write_config(key: str, value: str) -> None:
    """Append or update KEY=VALUE in ~/.yabby/config."""
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    lines = []
    found = False
    if CONFIG_FILE.exists():
        for line in CONFIG_FILE.read_text().splitlines():
            if line.startswith(f"{key}="):
                lines.append(f"{key}={value}")
                found = True
            else:
                lines.append(line)
    if not found:
        lines.append(f"{key}={value}")
    CONFIG_FILE.write_text("\n".join(lines) + "\n")


def read_config(key: str) -> str:
    if not CONFIG_FILE.exists():
        return ""
    for line in CONFIG_FILE.read_text().splitlines():
        if line.startswith(f"{key}="):
            return line.split("=", 1)[1]
    return ""


def append_env(key: str, value: str) -> None:
    """Append KEY=VALUE to ~/.yabby/.env (creating it if needed).

    Expands leading ~ and $HOME / $VAR references in the value before
    writing, because docker-compose's env-file parser does not do shell
    expansion — a literal "$HOME/yabby" would land in the file
    and break downstream consumers. Values containing whitespace, #, or
    quote characters are double-quoted (with backslash escaping) so
    .env parsers can reconstruct them correctly.
    """
    expanded = os.path.expanduser(os.path.expandvars(str(value)))
    if any(c in expanded for c in ' \t#"\'\\\n'):
        escaped = expanded.replace("\\", "\\\\").replace('"', '\\"')
        expanded = f'"{escaped}"'

    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    lines = []
    found = False
    if ENV_FILE.exists():
        for line in ENV_FILE.read_text().splitlines():
            if line.startswith(f"{key}="):
                lines.append(f"{key}={expanded}")
                found = True
            else:
                lines.append(line)
    if not found:
        lines.append(f"{key}={expanded}")
    ENV_FILE.write_text("\n".join(lines) + "\n")


# ---------------------------------------------------------------------------
# Step functions
# ---------------------------------------------------------------------------

def step_welcome(state: dict) -> None:
    """Step 0: Welcome panel."""
    console.print(
        Panel(
            "\n".join([
                "[bold cyan]yabby Setup Wizard[/bold cyan]",
                "",
                "This wizard will configure your local AI agent from scratch.",
                "",
                "[bold]What gets installed:[/bold]",
                "  • mlx-vlm.server + Qwen3.5 9B (TurboQuant 3-bit KV cache)",
                "  • 8-container Docker stack (gateway, prompt-shield, blocky, ",
                "    cloudflared, dozzle, egress-firewall, radicale, searxng;",
                "    plus ghost on the optional blog tunnel)",
                "  • Tailscale mesh VPN (optional exit node)",
                "  • restic encrypted backups to external drive",
                "  • macOS server defaults, launchd agents",
                "",
                "[bold]Estimated time:[/bold] ~15 minutes + model download",
                "(Model download: ~5.6 GB for mlx-community/Qwen3.5-9B-4bit)",
                "",
                "[dim]State is saved after each step — you can resume after interruption.[/dim]",
            ]),
            title="Welcome",
            border_style="cyan",
        )
    )

    if STATE_FILE.exists() and state["completed_steps"]:
        last = max(state["completed_steps"])
        console.print(
            f"\n[yellow]Found existing state — last completed step: {last}[/yellow]"
        )
        resume = confirm("Resume from where you left off?", default=True)
        if not resume:
            state["completed_steps"] = []
            state["data"] = {}
            save_state(state)
            console.print("[dim]Starting fresh.[/dim]")

    mark_complete(state, 0)


def step_system_check(state: dict) -> None:
    """Step 1: System checks — queries the Mini remotely."""
    console.rule("[bold]Step 1: System Check[/bold]")

    console.print(f"[dim]Querying {MINI_FQDN}...[/dim]")

    # RAM (bytes → GiB)
    mem_str = remote_output("sysctl -n hw.memsize 2>/dev/null || echo 0")
    try:
        ram_gib = int(mem_str) // 1073741824
    except ValueError:
        ram_gib = 0

    # Chip
    chip = remote_output(
        "sysctl -n machdep.cpu.brand_string 2>/dev/null || "
        "system_profiler SPHardwareDataType 2>/dev/null | awk -F': ' '/Chip/{print $2}' || echo unknown"
    )

    # Free disk on home filesystem (GiB)
    df_str = remote_output("df -k $HOME | tail -1 | awk '{print $4}'")
    try:
        free_disk = int(df_str) // 1024 // 1024  # KiB → GiB
    except ValueError:
        free_disk = 0

    apple_si = remote_ok("uname -m | grep -q arm64")

    table = Table(title=f"Mini System Summary ({MINI_FQDN})", show_header=False, box=None)
    table.add_column("Key", style="bold")
    table.add_column("Value")
    table.add_row("Chip", chip)
    table.add_row("RAM", f"{ram_gib} GiB" + (" [yellow](< 16 GiB — model choice limited)[/yellow]" if ram_gib < 16 else ""))
    table.add_row("Free Disk", f"{free_disk} GiB" + (" [red](< 50 GiB — model may not fit)[/red]" if free_disk < 50 else ""))
    table.add_row("Architecture", ("arm64 [green](Apple Silicon)[/green]" if apple_si else "x86_64 [red](Intel — not supported)[/red]"))
    console.print(table)

    if ram_gib < 16:
        console.print("[yellow]Warning: < 16 GiB RAM. Only gemma4:e4b (4.5B) will fit.[/yellow]")
    if free_disk < 50:
        console.print(
            "[red]Warning: < 50 GiB free disk space. The model download may fail. "
            "Free up space before continuing.[/red]"
        )
    if not apple_si:
        console.print("[red]Warning: Apple Silicon recommended. Intel is not supported for MLX.[/red]")
        if not confirm("Continue anyway (not recommended)?", default=False):
            sys.exit(1)

    # Check Docker on Mini (OrbStack was set up in bootstrap.sh)
    console.print("\n[dim]Checking Docker on Mini...[/dim]")
    if not remote_ok("docker info 2>/dev/null"):
        console.print("[yellow]Docker not responding on Mini — waiting for OrbStack...[/yellow]")
        with Progress(SpinnerColumn(), TextColumn("Waiting for Docker socket on Mini..."), console=console) as progress:
            progress.add_task("wait", total=None)
            for _ in range(30):
                if remote_ok("docker info 2>/dev/null"):
                    break
                time.sleep(2)
        if not remote_ok("docker info 2>/dev/null"):
            console.print("[red]Docker not available on Mini. Ensure OrbStack is running.[/red]")
            sys.exit(1)
    console.print("[green]Docker ready on Mini.[/green]")

    state["data"]["ram_gib"] = ram_gib
    state["data"]["chip"] = chip
    state["data"]["free_disk_gib"] = free_disk
    mark_complete(state, 1)


def step_install_dir(state: dict) -> None:
    """Step 2: Install directory — rsync repo to Mini."""
    console.rule("[bold]Step 2: Install Directory[/bold]")

    saved = state["data"].get("mini_install_dir", "")
    default = saved or "~/yabby"
    install_dir = prompt("Install directory on Mini", default=default)

    state["data"]["mini_install_dir"] = install_dir
    write_config("MINI_INSTALL_DIR", install_dir)

    console.print(f"\n[cyan]Syncing repo to Mini at {install_dir}...[/cyan]")
    remote_run(f"mkdir -p {shlex.quote(install_dir)}")
    remote_upload(PROJECT_DIR, install_dir, delete=True)
    console.print(f"[green]Repo synced to Mini: {install_dir}[/green]")
    mark_complete(state, 2)


def step_mlx_model(state: dict) -> None:
    """Step 3: mlx-lm dual-model setup.

    Dual-model architecture (v0.8.0): two mlx_lm.server instances:
      Port 11435: Qwen3-8B (tool calling, 86% accuracy, 4.3 GB)
      Port 11436: Qwen3.5-9B (reasoning/generation, 5.6 GB)
    Both use 3-bit KV cache quantization via the local --kv-bits patch.
    See tests/skill-bench/RECOMMENDATION-2026-04-10.md for the full story.
    """
    console.rule("[bold]Step 3: mlx-lm + Models[/bold]")

    # Verify mlx_lm.server is on PATH (install.sh runs `uv tool install mlx-lm`
    # before launching the wizard).
    if not remote_ok("which mlx_lm.server"):
        console.print("[red]mlx_lm.server not found. "
                      "Run: uv tool install mlx-lm[/red]")
        sys.exit(1)
    console.print("[green]mlx_lm.server found[/green]")

    # Models are HuggingFace repo IDs. Defaults match the v0.8.0 baselines.
    ram_gib = state["data"].get("ram_gib", 0)

    table = Table(title="Model Selection (dual mlx_lm.server)")
    table.add_column("Role", style="bold")
    table.add_column("Default model", style="cyan")
    table.add_column("Weights")
    table.add_column("Notes")
    table.add_row(
        "Tool (port 11435)",
        DEFAULT_MLX_TOOL_MODEL,
        "4.3 GB",
        "86% tool-call accuracy — handles agent cron turns",
        style="bold green",
    )
    table.add_row(
        "Reasoning (port 11436)",
        DEFAULT_MLX_REASON_MODEL,
        "5.6 GB",
        "Better long-form generation — blog, digest, wiki",
    )
    console.print(table)
    console.print("[dim]Both loaded simultaneously (~10 GB). 24 GB+ unified memory recommended.[/dim]")

    if ram_gib and ram_gib < 24:
        console.print(
            "[yellow]Warning: this Mini has <24 GB RAM. Both models may not fit "
            "simultaneously. Consider replacing the reasoning model with "
            "mlx-community/Qwen3-14B-4bit (8.3 GB, 4× slower).[/yellow]"
        )

    tool_model_id = prompt(
        "Tool model id (HuggingFace repo)", default=DEFAULT_MLX_TOOL_MODEL
    )
    reason_model_id = prompt(
        "Reasoning model id (HuggingFace repo)", default=DEFAULT_MLX_REASON_MODEL
    )

    state["data"]["mlx_tool_model_id"] = tool_model_id
    state["data"]["mlx_reason_model_id"] = reason_model_id
    # Legacy key — downstream steps that only expect one model get the tool model.
    state["data"]["mlx_model_id"] = tool_model_id
    state["data"]["model_tag"] = tool_model_id

    # mlx_lm.server downloads models from HuggingFace on first start.
    # We don't pre-pull — the cache directory is per-user and start.sh handles
    # the first-start download. Both servers share the same HF cache.
    console.print(
        "[dim]mlx_lm.server will download both models from HuggingFace on first "
        "start if not already cached. This may take several minutes per model.[/dim]"
    )

    # Write the OpenClaw auth-profiles.json on the Mini so the gateway can
    # route requests to the mlx-lm provider without failing on missing auth.
    # mlx_lm.server itself ignores the key; the gateway just requires the
    # profile file to exist for any provider name except "ollama".
    console.print(
        "[cyan]Writing OpenClaw auth-profiles.json for mlx-lm provider...[/cyan]"
    )
    auth_profile = {
        "version": 1,
        "profiles": {
            "mlx-lm:default": {
                "type": "api_key",
                "provider": "mlx-lm",
                "key": "not-needed-by-mlx-lm-server",
            }
        },
    }
    remote_run("mkdir -p ~/.yabby/agents/assistant/agent", check=True)
    auth_profile_path = "~/.yabby/agents/assistant/agent/auth-profiles.json"
    # remote_write_file resolves ~ internally via _resolve_remote_path, so the
    # path is safe to pass as-is. The follow-up chmod must ALSO resolve ~
    # because bash's `chmod 600 '~/...'` does NOT expand a single-quoted
    # tilde, and on a bare `chmod 600 ~/...` (no quoting) the tilde expands
    # but shell metacharacters in the path would be unsafe. Using
    # shlex.quote(_resolve_remote_path(...)) gets both safety and correctness.
    remote_write_file(
        auth_profile_path,
        json.dumps(auth_profile, indent=2),
    )
    # Lock down perms — it has a dummy key but set 0600 anyway for hygiene.
    remote_run(f"chmod 600 {shlex.quote(_resolve_remote_path(auth_profile_path))}")
    console.print(f"[green]auth-profiles.json written to Mini:{auth_profile_path}[/green]")

    mark_complete(state, 3)


def step_domain_email(state: dict) -> None:
    """Step 4: Domain + email setup.

    Runs AFTER step_agent_name so the assistant email default can be
    derived from the agent name (slugify_email lower/snake/ascii-fold).
    """
    console.rule("[bold]Step 4: Domain & Email[/bold]")

    saved_domain = state["data"].get("domain", "")
    domain = prompt("What domain will your assistant use? (e.g. example.com)", default=saved_domain)
    domain = domain.strip().lower().lstrip("@")

    # Derive the assistant email local-part from the agent name if the user
    # hasn't already saved a custom value.
    agent_name = state["data"].get("agent_name", "Yabby")
    default_local = slugify_email(agent_name)
    saved_assistant_email = state["data"].get("assistant_email", f"{default_local}@{domain}")
    assistant_email = prompt(
        f"Assistant email address (default derived from agent name '{agent_name}')",
        default=saved_assistant_email,
    )

    saved_owner_email = state["data"].get("owner_email", f"me@{domain}")
    owner_email = prompt("Your email address (where the assistant sends summaries)", default=saved_owner_email)

    state["data"]["domain"] = domain
    state["data"]["assistant_email"] = assistant_email
    state["data"]["owner_email"] = owner_email

    append_env("ASSISTANT_DOMAIN", domain)
    append_env("ASSISTANT_EMAIL", assistant_email)
    append_env("OWNER_EMAIL", owner_email)

    console.print(f"\n[green]Domain: {domain}[/green]")
    console.print(f"[green]Assistant: {assistant_email}[/green]")
    console.print(f"[green]Owner: {owner_email}[/green]")
    mark_complete(state, 4)


def step_agent_name(state: dict) -> None:
    """Step 19 — Agent Name: ask for the bot/agent persona name.

    Runs BEFORE step_domain_email (despite its high ID, which is historical).
    The name chosen here seeds the email local-part default in the next step
    via slugify_email — e.g. "Mac Mini" → mac_mini@example.com.
    """
    console.rule("[bold]Step 19 — Agent Name[/bold]")
    console.print(
        "Your OpenClaw agent needs a name. This is the persona it uses "
        "in Telegram messages, email signatures, and the blog. It will "
        "also seed the assistant's email address in the next step, e.g. "
        "'Mac Mini' → mac_mini@your-domain.com.\n"
    )

    default_name = state["data"].get("agent_name", "Yabby")
    # Use the wrapper so non-interactive mode can source this from the seed.
    name = prompt("Agent name", default=default_name).strip()
    if not name:
        name = default_name

    store_secret("OPENCLAW_AGENT_NAME", name)
    store_remote_secret("OPENCLAW_AGENT_NAME", name)
    state["data"]["agent_name"] = name
    append_env("AGENT_NAME", name)
    console.print(f"  [green]Agent name set: {name}[/green]")
    console.print(f"  [dim]Email local-part will default to: {slugify_email(name)}[/dim]")
    mark_complete(state, 19)


def step_cloudflare_dns(state: dict) -> None:
    """Step 5: Cloudflare DNS or manual."""
    console.rule("[bold]Step 5: DNS Setup[/bold]")

    domain = state["data"]["domain"]
    assistant_email = state["data"]["assistant_email"]

    use_cf = confirm(f"Is {domain} hosted on Cloudflare?", default=True)
    state["data"]["cloudflare_enabled"] = use_cf

    if use_cf:
        # In non-interactive mode we consume CLOUDFLARE_TOKEN from the seed.
        # If the seeded token fails verification (revoked, rotated, scope
        # stripped, whatever), we warn and skip DNS-record provisioning
        # rather than hard-exit the whole wizard — the assumption is that
        # a non-interactive rebuild is being driven by an operator whose
        # DNS records are already in place from a prior install. The token
        # is still persisted so downstream steps that DO need it (e.g. the
        # cloudflared tunnel) can try and fail loudly on their own schedule.
        if NON_INTERACTIVE:
            cf_token = get_secret("CLOUDFLARE_TOKEN") or ""
            if not cf_token:
                console.print("[red]CLOUDFLARE_TOKEN missing from seed/secrets.env — cannot proceed with CF DNS step.[/red]")
                sys.exit(1)
            console.print("Validating Cloudflare token (non-interactive, one attempt)...")
            if verify_cloudflare_token(cf_token):
                console.print("[green]Token valid.[/green]")
                zone_id = get_cloudflare_zone_id(cf_token, domain)
                if zone_id:
                    console.print(f"[green]Zone ID: {zone_id}[/green]")
                    store_secret("CLOUDFLARE_ZONE_ID", zone_id)
                    state["data"]["cloudflare_zone_id"] = zone_id
                    # Mail records (MX/SPF/DKIM/DMARC) are published by
                    # step_resend, which fetches them from the Resend API
                    # rather than guessing. Adding placeholder self-hosted
                    # records here was a leftover from the pre-Resend era
                    # and would clutter the zone with stale entries on a
                    # fresh install — see v0.7.2 release notes.
                else:
                    console.print(f"[yellow]Zone not found for {domain}; skipping DNS record provisioning. "
                                  f"Assuming records are already in place.[/yellow]")
            else:
                console.print(f"[yellow]WARNING: CLOUDFLARE_TOKEN failed verification. "
                              f"Skipping CF DNS provisioning — assuming records are already in place "
                              f"from a prior install. Rotate the token before final deployment.[/yellow]")
            mark_complete(state, 5)
            return

        # Interactive path unchanged below.
        # Deep link pre-selects the correct scopes and names the token.
        # permissionGroupKeys: dns_records:edit + zone:read
        cf_token_url = (
            "https://dash.cloudflare.com/profile/api-tokens/create"
            "?permissionGroupKeys=dns_records%3Aedit%2Czone%3Aread"
            "&name=yabby"
        )
        console.print(
            Panel(
                "\n".join([
                    "A browser will open with the token form pre-filled.",
                    "",
                    f"1. Scope the token to zone: [bold]{domain}[/bold]",
                    "2. Click [bold]Continue to summary[/bold] → [bold]Create Token[/bold]",
                    "3. Copy the token and paste it below",
                    "",
                    "[dim]Scopes pre-selected: Zone → DNS → Edit, Zone → Zone → Read[/dim]",
                ]),
                title="Cloudflare API Token",
                border_style="yellow",
            )
        )
        open_browser(cf_token_url)
        wait_for_enter("Press Enter once you have your token ready")

        for attempt in range(3):
            cf_token = prompt("Cloudflare API token", password=True)
            if not cf_token:
                continue
            console.print("Validating token...")
            if verify_cloudflare_token(cf_token):
                console.print("[green]Token valid.[/green]")
                break
            console.print(f"[red]Token invalid or could not be verified (attempt {attempt+1}/3).[/red]")
        else:
            console.print("[red]Failed to validate Cloudflare token after 3 attempts.[/red]")
            sys.exit(1)

        zone_id = get_cloudflare_zone_id(cf_token, domain)
        if not zone_id:
            console.print(f"[red]Could not find zone ID for {domain}. Is it in this Cloudflare account?[/red]")
            sys.exit(1)
        console.print(f"[green]Zone ID: {zone_id}[/green]")

        store_secret("CLOUDFLARE_TOKEN", cf_token)
        store_secret("CLOUDFLARE_ZONE_ID", zone_id)
        state["data"]["cloudflare_zone_id"] = zone_id

        # Mail records (MX/SPF/DKIM/DMARC) are published by step_resend,
        # which fetches them from the Resend API. We don't pre-publish
        # anything here.

    else:
        # Manual DNS path: step_resend will print the records Resend wants
        # for this domain. We don't pre-publish anything because Resend's
        # own MX/SPF/DKIM/DMARC records (fetched from the API) are the
        # source of truth — pre-Resend self-hosted-mail placeholders were
        # removed in v0.7.2.
        console.print(
            "[dim]No DNS records to add at this step — the next step (Resend) "
            "will print the records to publish.[/dim]"
        )

    mark_complete(state, 5)


def step_resend(state: dict) -> None:
    """Step 6: Resend email (outbound + inbound receiving)."""
    console.rule("[bold]Step 6: Email (Resend)[/bold]")

    domain = state["data"]["domain"]
    use_resend = confirm("Use Resend for reliable outbound email? (recommended)", default=True)
    state["data"]["resend_enabled"] = use_resend
    append_env("RESEND_ENABLED", "true" if use_resend else "false")

    if not use_resend:
        console.print("[dim]Direct sending configured. Deliverability may vary — consider Resend later.[/dim]")
        mark_complete(state, 6)
        return

    console.print(
        Panel(
            "\n".join([
                "1. Create a Resend account (browser will open)",
                f"2. Add your domain: [bold]{domain}[/bold]",
                "3. Verify the domain (add the DNS records it shows)",
                "4. Go to API Keys → Create API Key",
                "5. Copy the key and paste it below",
            ]),
            title="Resend Setup",
            border_style="yellow",
        )
    )
    open_browser("https://resend.com/signup")
    wait_for_enter("Press Enter once you have your Resend API key")

    for attempt in range(3):
        resend_key = prompt("Resend API key", password=True)
        if not resend_key:
            continue
        console.print("Validating key...")
        if verify_resend_key(resend_key):
            console.print("[green]Resend key valid.[/green]")
            break
        console.print(f"[red]Key invalid or could not be verified (attempt {attempt+1}/3).[/red]")
    else:
        console.print("[red]Failed to validate Resend key after 3 attempts. Skipping Resend.[/red]")
        state["data"]["resend_enabled"] = False
        append_env("RESEND_ENABLED", "false")
        mark_complete(state, 6)
        return

    store_secret("RESEND_API_KEY", resend_key)
    state["data"]["resend_key_stored"] = True

    # If Cloudflare is configured, drive the entire Resend setup via API:
    # register the domain if it isn't already, enable receiving, fetch the
    # DNS records Resend wants, publish them via Cloudflare, then trigger
    # verification. Each step is idempotent so re-running the wizard is safe.
    if state["data"].get("cloudflare_enabled") and state["data"].get("cloudflare_zone_id"):
        cf_token = get_secret("CLOUDFLARE_TOKEN")
        zone_id = state["data"]["cloudflare_zone_id"]
        # Resend region for new-domain creation. us-east-1 is Resend's own
        # default; APAC users can override later via the dashboard. Existing
        # domains keep whichever region they were created in.
        resend_region = "us-east-1"
        try:
            # 1. Find existing or create the domain.
            list_resp = httpx.get(
                "https://api.resend.com/domains",
                headers={"Authorization": f"Bearer {resend_key}"},
                timeout=10,
            )
            list_resp.raise_for_status()
            existing = [
                d for d in list_resp.json().get("data", [])
                if d.get("name") == domain
            ]
            if existing:
                domain_id = existing[0].get("id")
                console.print(
                    f"[cyan]Resend domain {domain} already registered "
                    f"(id {domain_id[:8] if domain_id else '?'}...)[/cyan]"
                )
            else:
                console.print(
                    f"[cyan]Registering {domain} with Resend "
                    f"(region {resend_region})...[/cyan]"
                )
                create_resp = httpx.post(
                    "https://api.resend.com/domains",
                    headers={
                        "Authorization": f"Bearer {resend_key}",
                        "Content-Type": "application/json",
                    },
                    json={"name": domain, "region": resend_region},
                    timeout=15,
                )
                if create_resp.status_code not in (200, 201):
                    console.print(
                        f"[red]Resend domain creation failed "
                        f"(HTTP {create_resp.status_code}): "
                        f"{create_resp.text[:200]}[/red]"
                    )
                    mark_complete(state, 6)
                    return
                domain_id = create_resp.json().get("id")
                console.print(
                    f"[green]Created Resend domain id "
                    f"{domain_id[:8] if domain_id else '?'}...[/green]"
                )

            # 2. Enable receiving (idempotent).
            if domain_id:
                _enable_resend_receiving(resend_key, domain_id)

            # 3. Fetch the full record list. The list endpoint only returns
            #    summary metadata; GET /domains/{id} returns the top-level
            #    `records` array we need.
            detail_resp = httpx.get(
                f"https://api.resend.com/domains/{domain_id}",
                headers={"Authorization": f"Bearer {resend_key}"},
                timeout=10,
            )
            detail_resp.raise_for_status()
            dns_records = detail_resp.json().get("records", [])

            if not dns_records:
                console.print(
                    "[yellow]No DNS records returned from Resend — verify "
                    "the domain in the Resend dashboard manually.[/yellow]"
                )
            else:
                console.print(
                    f"[cyan]Publishing {len(dns_records)} Resend DNS "
                    f"records via Cloudflare...[/cyan]"
                )
                for rec in dns_records:
                    rtype = rec.get("type", "TXT")
                    raw_name = rec.get("name") or ""
                    # Resend returns relative names ('send', 'resend._domainkey',
                    # or '' for the apex). Convert to FQDNs for Cloudflare.
                    if not raw_name:
                        rec_name = domain
                    elif raw_name == domain or raw_name.endswith(f".{domain}"):
                        rec_name = raw_name
                    else:
                        rec_name = f"{raw_name}.{domain}"
                    rec_value = rec.get("value", rec.get("content", ""))
                    rec_priority = rec.get("priority")
                    ok_flag = add_cloudflare_dns_record(
                        cf_token, zone_id, rtype, rec_name, rec_value,
                        priority=rec_priority,
                    )
                    status = "[green]✓[/green]" if ok_flag else "[yellow]skipped[/yellow]"
                    console.print(f"  {status} {rtype} {rec_name}")

            # 4. Trigger Resend's verification (idempotent — safe to call
            #    even if the domain is already verified).
            try:
                httpx.post(
                    f"https://api.resend.com/domains/{domain_id}/verify",
                    headers={"Authorization": f"Bearer {resend_key}"},
                    timeout=10,
                )
            except Exception:
                pass  # surfaced via the dashboard, not blocking
        except Exception as exc:
            console.print(f"[yellow]Resend setup hit an error: {exc}[/yellow]")
            console.print(
                "[yellow]Complete the setup manually from the Resend "
                "dashboard.[/yellow]"
            )
    else:
        console.print(
            "\n[yellow]Add the DNS records shown in your Resend dashboard "
            "to your DNS provider.[/yellow]"
        )
        # Still try to enable receiving even without Cloudflare auto-DNS
        _enable_resend_receiving_by_domain(resend_key, domain)

    mark_complete(state, 6)


def step_telegram(state: dict) -> None:
    """Step 7: Telegram bot setup."""
    console.rule("[bold]Step 7: Telegram[/bold]")

    console.print(
        Panel(
            "\n".join([
                "1. Open Telegram → [bold]@BotFather[/bold] (browser will open)",
                "2. Send: [bold]/newbot[/bold]",
                "3. Choose a display name (e.g. 'Yabby') and a username (e.g. yabby_bot)",
                "4. Copy the token BotFather gives you",
            ]),
            title="Create Your Telegram Bot",
            border_style="yellow",
        )
    )
    open_browser("https://t.me/BotFather")
    wait_for_enter("Press Enter once you have your bot token")

    bot_info = None
    for attempt in range(3):
        tg_token = prompt("Telegram bot token", password=True)
        if not tg_token:
            continue
        console.print("Validating token...")
        bot_info = verify_telegram_token(tg_token)
        if bot_info:
            console.print(f"[green]Bot valid: @{bot_info.get('username')} ({bot_info.get('first_name')})[/green]")
            state["data"]["telegram_bot_username"] = bot_info.get("username", "")
            break
        console.print(f"[red]Token invalid (attempt {attempt+1}/3).[/red]")
    else:
        console.print("[red]Failed to validate Telegram token after 3 attempts.[/red]")
        sys.exit(1)

    store_secret("TELEGRAM_BOT_TOKEN", tg_token)

    console.print(
        Panel(
            "\n".join([
                "1. Open [bold]@userinfobot[/bold] on Telegram (browser will open)",
                "2. Start the bot — it will reply with your numeric user ID",
                "3. Copy the [bold]Id[/bold] field (e.g. 123456789)",
            ]),
            title="Get Your Telegram User ID",
            border_style="yellow",
        )
    )
    open_browser("https://t.me/userinfobot")
    wait_for_enter("Press Enter once you have your user ID")

    tg_user_id = prompt("Your Telegram numeric user ID")
    tg_user_id = tg_user_id.strip()
    if not tg_user_id.lstrip("-").isdigit():
        console.print("[yellow]Warning: That doesn't look like a numeric ID. Proceeding anyway.[/yellow]")

    store_secret("TELEGRAM_USER_ID", tg_user_id)
    # health-check.sh reads TELEGRAM_CHAT_ID; for DMs the chat_id == user_id
    store_secret("TELEGRAM_CHAT_ID", tg_user_id)
    # Mirror to Mini's Keychain for health-check.sh and alerts
    store_remote_secret("TELEGRAM_BOT_TOKEN", tg_token)
    store_remote_secret("TELEGRAM_USER_ID", tg_user_id)
    store_remote_secret("TELEGRAM_CHAT_ID", tg_user_id)
    state["data"]["telegram_user_id_set"] = True
    mark_complete(state, 7)


def _write_vdirsyncer_config(state: dict, calendars: dict[str, str]) -> None:
    """Materialize ~/.config/vdirsyncer/config and create Radicale collections via MKCALENDAR."""
    # Map env key → human-friendly calendar name
    cal_names = {
        "ICAL_ICLOUD_URL": "icloud",
        "ICAL_GOOGLE_URL": "google",
        "ICAL_WORK_URL": "work",
    }

    radicale_user = state["data"].get("assistant_email", "assistant").split("@")[0]
    radicale_password = ""
    # Try to read the Radicale password from stored secrets
    try:
        radicale_password = get_secret("RADICALE_PASSWORD") or ""
    except Exception:
        pass

    sections = [
        "[general]",
        "status_path = \"~/.local/share/vdirsyncer/status\"",
        "",
    ]

    for env_key, url in calendars.items():
        name = cal_names.get(env_key, env_key.lower().replace("ical_", "").replace("_url", ""))
        # webcal:// → https:// rewrite (already done in some paths, but be safe)
        if url.startswith("webcal://"):
            url = "https://" + url[len("webcal://"):]

        sections.append(f"[pair {name}]")
        sections.append(f"a = \"{name}_remote\"")
        sections.append(f"b = \"{name}_local\"")
        sections.append("collections = null")
        sections.append("")
        sections.append(f"[storage {name}_remote]")
        sections.append("type = \"http\"")
        sections.append(f"url = \"{url}\"")
        sections.append("read_only = true")
        sections.append("")
        sections.append(f"[storage {name}_local]")
        sections.append("type = \"caldav\"")
        sections.append(f"url = \"http://127.0.0.1:5232/{radicale_user}/{name}/\"")
        sections.append(f"username = \"{radicale_user}\"")
        sections.append(f"password = \"{radicale_password}\"")
        sections.append("")

    config_content = "\n".join(sections) + "\n"

    # Write locally
    vdirsyncer_dir = Path.home() / ".config" / "vdirsyncer"
    vdirsyncer_dir.mkdir(parents=True, exist_ok=True)
    (vdirsyncer_dir / "config").write_text(config_content)
    console.print(f"[green]vdirsyncer config written to {vdirsyncer_dir / 'config'}[/green]")

    # Write to Mini and create Radicale calendars via MKCALENDAR
    remote_run("mkdir -p ~/.config/vdirsyncer")
    remote_write_file("~/.config/vdirsyncer/config", config_content)
    console.print("[green]vdirsyncer config synced to Mini.[/green]")

    for env_key in calendars:
        name = cal_names.get(env_key, env_key.lower().replace("ical_", "").replace("_url", ""))
        # Create the calendar collection on Radicale via MKCALENDAR.
        # `radicale_user` and `name` are interpolated into a URL path —
        # validate they're URL-path-safe (alnum + dash + underscore) so
        # the agent can't be tricked into MKCALENDARing an arbitrary path,
        # and so the URL doesn't break if a future name contains spaces.
        if not re.fullmatch(r"[A-Za-z0-9_\-]+", radicale_user) \
           or not re.fullmatch(r"[A-Za-z0-9_\-]+", name):
            console.print(f"[red]Refusing to MKCALENDAR with unsafe path "
                          f"components: user={radicale_user!r} name={name!r}[/red]")
            continue
        mkcal_cmd = (
            f"curl -sf -X MKCALENDAR"
            f" -u {shlex.quote(radicale_user)}:{shlex.quote(radicale_password)}"
            f" http://127.0.0.1:5232/{radicale_user}/{name}/ || true"
        )
        remote_run(mkcal_cmd)
        console.print(f"  Calendar collection [bold]{name}[/bold] created on Radicale")


def step_calendars(state: dict) -> None:
    """Step 8: Calendar feeds (all optional)."""
    console.rule("[bold]Step 8: Calendar Feeds (optional)[/bold]")

    console.print(
        Panel(
            "All calendar sources are optional. Press Enter to skip any you don't want.",
            border_style="dim",
        )
    )

    calendars: dict[str, str] = {}

    # iCloud
    console.print(
        "\n[bold]iCloud Calendar[/bold]\n"
        "  In Calendar.app → right-click any calendar → Share → Public Calendar → copy URL"
    )
    icloud_url = prompt("iCloud calendar URL (or Enter to skip)", default="")
    if icloud_url.strip():
        # webcal:// is iCloud's shared-calendar scheme but curl/vdirsyncer
        # need https:// — they serve the same content over TLS.
        url = icloud_url.strip().replace("webcal://", "https://", 1)
        calendars["ICAL_ICLOUD"] = url

    # Google
    console.print(
        "\n[bold]Google Calendar[/bold]\n"
        "  calendar.google.com → Settings (⚙) → your calendar → 'Secret address in iCal format'"
    )
    if confirm("Open Google Calendar settings in browser?", default=False):
        open_browser("https://calendar.google.com/calendar/r/settings")
    google_url = prompt("Google Calendar iCal URL (or Enter to skip)", default="")
    if google_url.strip():
        calendars["ICAL_GOOGLE"] = google_url.strip().replace("webcal://", "https://", 1)

    # Work / other
    console.print(
        "\n[bold]Work / Other Calendar[/bold]\n"
        "  Microsoft 365: Outlook Web → Calendar → Share → Get a link → ICS format\n"
        "  Any other CalDAV/iCal provider: paste the .ics URL"
    )
    work_url = prompt("Work calendar iCal URL (or Enter to skip)", default="")
    if work_url.strip():
        calendars["ICAL_WORK"] = work_url.strip().replace("webcal://", "https://", 1)

    for key, value in calendars.items():
        store_secret(key, value)

    # Materialize vdirsyncer config if any calendars were provided
    if calendars:
        _write_vdirsyncer_config(state, calendars)

    state["data"]["calendar_count"] = len(calendars)
    console.print(f"\n[green]{len(calendars)} calendar source(s) configured.[/green]")
    mark_complete(state, 8)


def step_email_forwarding(state: dict) -> None:
    """Step 9: Email forwarding reminder."""
    console.rule("[bold]Step 9: Email Forwarding[/bold]")

    domain = state["data"]["domain"]
    assistant_email = state["data"]["assistant_email"]

    console.print(
        Panel(
            "\n".join([
                f"To receive emails in the agent, forward your mail to: [bold]{assistant_email}[/bold]",
                "",
                "[bold]iCloud Mail:[/bold]",
                "  icloud.com → Settings → Mail → Forward my email to → enter address",
                "",
                "[bold]Gmail:[/bold]",
                "  Settings (⚙) → See all settings → Forwarding and POP/IMAP",
                "  → Add a forwarding address → enter address → confirm",
                "",
                "[bold]Other providers:[/bold]",
                "  Find 'mail forwarding' or 'auto-forward' in your provider's settings.",
                f"  Forward to: {assistant_email}",
                "",
                "[dim]This step is optional — you can set it up later.[/dim]",
            ]),
            title="Set Up Email Forwarding",
            border_style="yellow",
        )
    )

    wait_for_enter("Press Enter when you've set up forwarding (or to skip and do it later)")
    mark_complete(state, 9)


def step_generate_configs(state: dict) -> None:
    """Step 10: Generate configs."""
    console.rule("[bold]Step 10: Generate Configs[/bold]")

    domain = state["data"]["domain"]
    assistant_email = state["data"]["assistant_email"]
    owner_email = state["data"]["owner_email"]
    agent_name = state["data"].get("agent_name", "Yabby")
    model_tag = state["data"].get("model_tag", "gemma4:26b")
    install_dir = state["data"].get("yabby_dir", str(PROJECT_DIR))

    # SearXNG secret — honour any value that's already in secrets.env
    # (e.g. from the non-interactive seed flow, which pre-generates these
    # via generate_internal_secret). Only mint a fresh one if nothing exists.
    searxng_secret = get_secret("SEARXNG_SECRET")
    if not searxng_secret:
        searxng_secret = run_output(["openssl", "rand", "-hex", "32"])
        store_secret("SEARXNG_SECRET", searxng_secret)
    store_remote_secret("SEARXNG_SECRET", searxng_secret)

    # Gateway token — same pattern: reuse any existing value so the seed
    # path doesn't rotate tokens behind the user's back on every re-run.
    gateway_token = get_secret("OPENCLAW_GATEWAY_TOKEN")
    if not gateway_token:
        gateway_token = run_output(["openssl", "rand", "-hex", "32"])
        store_secret("OPENCLAW_GATEWAY_TOKEN", gateway_token)
    store_remote_secret("OPENCLAW_GATEWAY_TOKEN", gateway_token)

    # Persist env vars
    mini_install_dir = state["data"].get("mini_install_dir", "~/yabby")
    append_env("SEARXNG_SECRET", searxng_secret)
    append_env("YABBY_DIR", mini_install_dir)
    append_env("YABBY_CONFIG_DIR", "$HOME/.yabby")
    append_env("MLX_MODEL_ID", model_tag)
    append_env("MLX_TOOL_MODEL", model_tag)  # openclaw.json uses ${MLX_TOOL_MODEL}
    append_env("OWNER_EMAIL", owner_email)
    append_env("ASSISTANT_EMAIL", assistant_email)
    append_env("DOMAIN", domain)
    append_env("AGENT_NAME", agent_name)
    append_env("TZ", remote_output("readlink /etc/localtime 2>/dev/null | sed 's|.*/zoneinfo/||'") or "UTC")

    # Resolve the Mini's Tailscale FQDN once and persist it. openclaw.json's
    # controlUi.allowedOrigins uses ${TAILSCALE_FQDN} so the agent's web UI
    # accepts requests via the tailnet hostname (per-user, never hardcoded).
    tailscale_fqdn = remote_output(
        "tailscale status --json 2>/dev/null | "
        "python3 -c \"import json,sys; "
        "d=json.load(sys.stdin); "
        "print(d.get('Self',{}).get('DNSName','').rstrip('.'))\""
    )
    if tailscale_fqdn:
        append_env("TAILSCALE_FQDN", tailscale_fqdn)
    else:
        # Tailscale not yet up at this point — fall back to a placeholder
        # the user can edit later. The wizard tailscale step (step 11) will
        # have a chance to re-write this.
        tailscale_fqdn = "localhost"
        console.print("[yellow]Tailscale FQDN not yet resolvable — using 'localhost' placeholder. "
                      "Re-run step 11 (Tailscale) to populate it.[/yellow]")

    # Patch openclaw.json with domain / email / Tailscale / Telegram variables.
    #
    # NOTE on the substitution set: OpenClaw itself can resolve ${VAR}
    # references at runtime for schema fields marked as secret-ref capable
    # (e.g. gateway.auth.token, channels.telegram.botToken). Those get the
    # value from the gateway's process env — we added secrets.env to the
    # gateway's env_file list in 52dce61 exactly so this works.
    #
    # BUT OpenClaw does NOT resolve ${VAR} on non-secret-ref fields like
    # channels.telegram.allowFrom[] or channels.telegram.defaultTo. Those
    # are plain strings and the literal '${TELEGRAM_USER_ID}' ends up in
    # the live config, causing:
    #   - dmPolicy:allowlist to reject every real message because the real
    #     numeric user ID never matches the literal placeholder string
    #   - cron failure-notification delivery to fail with
    #     'Telegram recipient must be a numeric chat ID' when the defaultTo
    #     expansion produces 'user' instead of 'user:<numeric_id>'
    #
    # Both were surfaced during the dress-rehearsal flow when a real user
    # Telegram message went silently into the void. The fix is to include
    # TELEGRAM_USER_ID in the static substitute_template() set here so the
    # literal placeholder never lands in the rendered config.
    #
    # TELEGRAM_BOT_TOKEN and OPENCLAW_GATEWAY_TOKEN are deliberately NOT in
    # this set — those ARE secret-ref fields and must NOT be baked into the
    # on-disk config (the whole point of env_file + secret:// is that the
    # token stays out of the persisted config file).
    if OPENCLAW_JSON.exists():
        content = OPENCLAW_JSON.read_text()
        tg_user_id = get_secret("TELEGRAM_USER_ID") or ""
        if not tg_user_id:
            console.print("[yellow]Warning: TELEGRAM_USER_ID missing from secrets.env at openclaw.json render time. "
                          "Telegram DM allowlist and cron failure notifications will be broken "
                          "until it's set and the wizard is re-run.[/yellow]")
        content = substitute_template(content, {
            "DOMAIN": domain,
            "ASSISTANT_EMAIL": assistant_email,
            "OWNER_EMAIL": owner_email,
            "AGENT_NAME": agent_name,
            "TAILSCALE_FQDN": tailscale_fqdn,
            "MLX_MODEL_ID": model_tag,
            "TELEGRAM_USER_ID": tg_user_id,
        })
        out_path = CONFIG_DIR / "openclaw.json"
        out_path.write_text(content)
        console.print(f"[green]openclaw.json written to {out_path}[/green]")

    write_config("MINI_INSTALL_DIR", mini_install_dir)
    write_config("TAILSCALE_EXIT_NODE", "false")

    # Radicale config + users — was previously set up by hand during the
    # initial dogfood install and never codified. The radicale container
    # bind-mounts ${HOME}/.yabby/radicale/config:/config:ro and
    # expects /config/config (main config) + /config/users (htpasswd) to
    # exist, or it crash-loops with "Failed to load config file".
    #
    # - radicale_user is the local-part of the assistant email.
    # - radicale_password comes from the seed or is generated fresh.
    # - The health check uses a separate "health" user with its own
    #   password so the healthcheck script in docker-compose doesn't
    #   need the real agent credentials.
    console.print("[cyan]Rendering radicale config + users...[/cyan]")
    radicale_dir = CONFIG_DIR / "radicale"
    (radicale_dir / "config").mkdir(parents=True, exist_ok=True)
    (radicale_dir / "data").mkdir(parents=True, exist_ok=True)

    radicale_config_src = PROJECT_DIR / "configs" / "radicale-config"
    radicale_config_dst = radicale_dir / "config" / "config"
    if radicale_config_src.exists():
        radicale_config_dst.write_text(radicale_config_src.read_text())
        radicale_config_dst.chmod(0o644)

    radicale_user = assistant_email.split("@")[0] if "@" in assistant_email else "assistant"
    radicale_password = get_secret("RADICALE_PASSWORD") or ""
    radicale_health_password = get_secret("RADICALE_HEALTH_PASSWORD") or ""

    if not radicale_password or not radicale_health_password:
        console.print("[yellow]  RADICALE_PASSWORD / RADICALE_HEALTH_PASSWORD missing — "
                      "radicale htpasswd not generated. Seed should provide these, "
                      "or they should be minted earlier in the NI flow.[/yellow]")
    else:
        import subprocess as _sp
        def _htpasswd_line(user: str, pw: str) -> str:
            # htpasswd -bnBC 12 prints "user:bcrypt-hash" to stdout without
            # touching any file. -n = no-update, -b = batch (pw on CLI),
            # -B = bcrypt, -C 12 = cost factor 12.
            r = _sp.run(
                ["/usr/sbin/htpasswd", "-bnBC", "12", user, pw],
                capture_output=True, text=True, check=True,
            )
            return r.stdout.strip()
        users_lines = [
            _htpasswd_line(radicale_user, radicale_password),
            _htpasswd_line("health", radicale_health_password),
        ]
        users_file = radicale_dir / "config" / "users"
        users_file.write_text("\n".join(users_lines) + "\n")
        users_file.chmod(0o600)
        console.print(f"[green]  radicale htpasswd written ({len(users_lines)} users)[/green]")

    # Copy feeds.json to ~/.yabby/ if it doesn't already exist
    # (don't overwrite — user may have customised it via manage-feeds skill)
    feeds_src = PROJECT_DIR / "configs" / "feeds.json"
    feeds_dst = CONFIG_DIR / "feeds.json"
    if feeds_src.exists() and not feeds_dst.exists():
        feeds_dst.write_text(feeds_src.read_text())
        feeds_dst.chmod(0o644)
        console.print("[green]  feeds.json copied to ~/.yabby/feeds.json[/green]")
    elif feeds_dst.exists():
        console.print("[dim]  feeds.json already exists at ~/.yabby/ — not overwriting[/dim]")

    # Rsync generated configs to Mini
    console.print("[cyan]Syncing configs to Mini...[/cyan]")
    remote_run(f"mkdir -p ~/.yabby")
    remote_upload(CONFIG_DIR, "~/.yabby/")

    console.print("[green]Configs generated and synced to Mini.[/green]")
    mark_complete(state, 10)


def step_tailscale(state: dict) -> None:
    """Step 11: Tailscale setup."""
    console.rule("[bold]Step 11: Tailscale[/bold]")

    if not shutil.which("tailscale"):
        console.print("[red]tailscale not found on PATH. Install via: brew install tailscale[/red]")
        if not confirm("Skip Tailscale setup?", default=False):
            sys.exit(1)
        mark_complete(state, 11)
        return

    connected = tailscale_connected()
    if not connected:
        console.print("[yellow]Tailscale not connected.[/yellow]")
        if NON_INTERACTIVE:
            # First-time tailscale auth needs a browser round-trip — we
            # can't drive that from a headless run. Warn, mark the step
            # complete, and move on. The rehearsal presumes the Mini is
            # already on the tailnet (install.sh joins Tailscale before
            # launching the wizard).
            console.print(
                "[yellow]Non-interactive mode: skipping `tailscale up` "
                "(no TTY for browser auth). Run the step manually if this "
                "machine is not yet on the tailnet.[/yellow]"
            )
            mark_complete(state, 11)
            return
        open_browser("https://login.tailscale.com/start")
        console.print("A browser window has opened — log in and authenticate this device.")
        console.print("Then run [bold]tailscale up[/bold] if prompted, or authenticate in the browser.\n")
        subprocess.run(["tailscale", "up"], check=False)
        with Progress(SpinnerColumn(), TextColumn("Waiting for Tailscale connection..."), console=console) as progress:
            task = progress.add_task("wait", total=None)
            for _ in range(60):
                if tailscale_connected():
                    break
                time.sleep(2)
        if not tailscale_connected():
            console.print("[yellow]Tailscale still not connected — continuing without it.[/yellow]")
            mark_complete(state, 11)
            return
    console.print("[green]Tailscale connected.[/green]")

    console.print(Panel(
        "[bold]Traffic separation — how this works:[/bold]\n\n"
        "Exit node clients (laptops, phones, tablets) route their internet traffic\n"
        "through this Mac, but [bold]bypass Blocky and the egress firewall[/bold]:\n\n"
        "  • Egress firewall operates on the [dim]DOCKER-USER[/dim] iptables chain inside\n"
        "    OrbStack's Linux VM — it only fires for Docker container traffic.\n"
        "    Tailscale exit node traffic is native macOS networking and never\n"
        "    touches it.\n\n"
        "  • Blocky DNS is used by containers via explicit [dim]dns: 172.27.0.53[/dim]\n"
        "    in docker-compose.yml. Exit node clients use their own DNS unless\n"
        "    the tailnet is configured to override it — [bold]do not do that[/bold].\n\n"
        "[bold yellow]Important:[/bold yellow] in the Tailscale admin console → DNS, do [bold]NOT[/bold]\n"
        "add this machine's Tailscale IP as a nameserver. That would route\n"
        "all exit node clients' DNS through Blocky, which is not the intent.\n"
        "OpenClaw containers get Blocky; your devices get clean routing.",
        title="Exit Node — Traffic Separation",
        border_style="dim",
    ))

    exit_node = confirm("Set this Mac as a Tailscale exit node?", default=True)
    state["data"]["tailscale_exit_node"] = exit_node

    if exit_node:
        # Run on Mini — bootstrap.sh already ran tailscale up --advertise-exit-node,
        # but use tailscale set for idempotency (doesn't reset other flags)
        remote_run("tailscale set --advertise-exit-node 2>/dev/null || true")
        write_config("TAILSCALE_EXIT_NODE", "true")
        open_browser("https://login.tailscale.com/admin/machines")
        console.print(
            Panel(
                "\n".join([
                    "1. In the Tailscale admin console (just opened), find this machine",
                    "2. Click the three-dot menu → [bold]Edit route settings[/bold]",
                    "3. Enable [bold]Use as exit node[/bold]",
                    "",
                    "[bold]DNS — leave this alone:[/bold]",
                    "  admin console → DNS → do NOT add this machine as a nameserver",
                    "  Exit node clients should use their own DNS, not Blocky",
                    "",
                    "[bold]Client setup (after approval):[/bold]",
                    "  macOS:     Tailscale menu bar → Exit node → this machine",
                    "  iOS/iPadOS: Settings → Exit node → this machine",
                    "",
                    f"[bold]If behind Eero:[/bold] port forward UDP 41641 → {local_ip() or 'this machine'}",
                ]),
                title="Approve Exit Node",
                border_style="yellow",
            )
        )
        wait_for_enter("Press Enter once you've approved the exit node in the admin console")
    else:
        remote_run("tailscale set --advertise-exit-node=false 2>/dev/null || true")
        write_config("TAILSCALE_EXIT_NODE", "false")

    # Tailscale serve for Dozzle — runs on Mini
    console.print("\n[cyan]Configuring Tailscale serve for Dozzle on Mini...[/cyan]")
    rc = remote_run("tailscale serve --bg http://127.0.0.1:9999 2>/dev/null").returncode
    if rc == 0:
        ts_hostname = remote_output("tailscale status --json | python3 -c \"import sys,json; print(json.load(sys.stdin).get('Self',{}).get('HostName',''))\"")
        console.print(f"[green]Dozzle accessible at: https://{ts_hostname}:9999[/green]")
        state["data"]["dozzle_ts_url"] = f"https://{ts_hostname}:9999"
    else:
        console.print("[yellow]tailscale serve failed — Dozzle will be localhost-only.[/yellow]")

    mark_complete(state, 11)


def step_pin_images(state: dict) -> None:
    """Step 12: Pin Docker image digests."""
    console.rule("[bold]Step 12: Pin Docker Image Digests[/bold]")

    console.print(
        "Pulling all images and pinning SHA256 digests in docker-compose.yml.\n"
        "This ensures reproducible, tamper-evident deployments.\n"
        "[dim]This may take several minutes.[/dim]"
    )

    if not remote_ok("docker info 2>/dev/null"):
        console.print("[yellow]Docker not running on Mini — skipping image pinning.[/yellow]")
        mark_complete(state, 12)
        return

    # Extract image references from local docker-compose.yml
    compose_content = DOCKER_COMPOSE.read_text()
    image_pattern = re.compile(r"^\s+image:\s+(.+?)(?:@sha256:[0-9a-f]+)?\s*$", re.MULTILINE)
    image_refs = [m.group(1).strip() for m in image_pattern.finditer(compose_content)]
    real_images = [img for img in image_refs if img and not img.startswith("#")]

    if not real_images:
        console.print("[yellow]No images found in docker-compose.yml to pin.[/yellow]")
        mark_complete(state, 12)
        return

    with Progress(
        SpinnerColumn(),
        TextColumn("[progress.description]{task.description}"),
        BarColumn(),
        TaskProgressColumn(),
        TimeElapsedColumn(),
        console=console,
    ) as progress:
        task = progress.add_task("Pinning images...", total=len(real_images))
        for image in real_images:
            base_image = image.split("@")[0]
            progress.update(task, description=f"Pinning {base_image.split('/')[-1][:30]}")
            # Pull and inspect on Mini
            pull_ok = remote_ok(f"docker pull {shlex.quote(image)} 2>&1")
            if pull_ok:
                digest_ref = remote_output(
                    f"docker inspect --format='{{{{index .RepoDigests 0}}}}' {shlex.quote(base_image)} 2>/dev/null"
                )
                digest = digest_ref.split("@", 1)[1] if "@" in digest_ref else ""
            else:
                digest = ""

            if digest:
                pin_docker_compose_image(DOCKER_COMPOSE, image, digest)
                console.print(f"  [green]✓[/green] {base_image.split('/')[-1]}: {digest[:20]}...")
            else:
                console.print(f"  [yellow]✗[/yellow] Could not pin {image} — skipping")
            progress.advance(task)

    # Rsync updated docker-compose.yml to Mini
    install_dir = state["data"].get("mini_install_dir", "~/yabby")
    remote_upload(DOCKER_COMPOSE, f"{install_dir}/docker-compose.yml")
    console.print("[green]docker-compose.yml pinned and synced to Mini.[/green]")
    mark_complete(state, 12)


def step_macos_defaults(state: dict) -> None:
    """Step 13: macOS user-level defaults on Mini (non-interactive subset).

    bootstrap.sh already handled the sudo-required settings (pmset, firewall,
    hostname, timezone). Here we apply the user-level NSGlobalDomain / app
    defaults that don't require sudo and don't need interactive input.
    """
    console.rule("[bold]Step 13: macOS Server Defaults[/bold]")

    console.print(
        "Applying user-level macOS defaults on Mini:\n"
        "  • App Nap off, animations off, window state restoration off\n"
        "  • Crash reporter dialogs silent\n"
        "  • Notification Centre disabled\n"
        "  • Fast key repeat\n\n"
        "[dim](System-level settings were applied in bootstrap.sh)[/dim]"
    )

    if not confirm("Apply macOS defaults on Mini?", default=True):
        console.print("[dim]Skipped.[/dim]")
        mark_complete(state, 13)
        return

    headless_defaults = textwrap.dedent("""\
        defaults write NSGlobalDomain NSAppSleepDisabled                -bool true
        defaults write NSGlobalDomain NSQuitAlwaysKeepsWindows          -bool false
        defaults write NSGlobalDomain NSDisableAutomaticTermination      -bool true
        defaults write NSGlobalDomain NSAutomaticWindowAnimationsEnabled -bool false
        defaults write NSGlobalDomain NSScrollAnimationEnabled           -bool false
        defaults write NSGlobalDomain KeyRepeat                          -int 1
        defaults write NSGlobalDomain InitialKeyRepeat                   -int 10
        defaults write NSGlobalDomain ApplePressAndHoldEnabled           -bool false
        defaults write com.apple.screensaver idleTime                    0
        defaults write com.apple.finder DisableAllAnimations             -bool true
        defaults write com.apple.CrashReporter DialogType               none
        defaults write com.apple.SubmitDiagInfo AutoSubmit               -bool false 2>/dev/null || true
        defaults write com.apple.Siri SiriEnabled                        -bool false 2>/dev/null || true
        defaults write com.apple.Siri StatusMenuVisible                  -bool false 2>/dev/null || true
        launchctl unload -w /System/Library/LaunchAgents/com.apple.notificationcenterui.plist 2>/dev/null || true
    """)

    remote_write_file("/tmp/od-defaults.sh", headless_defaults)
    rc = remote_run("bash /tmp/od-defaults.sh").returncode
    if rc == 0:
        console.print("[green]macOS defaults applied on Mini.[/green]")
    else:
        console.print("[yellow]Some defaults commands returned errors (may be non-fatal).[/yellow]")

    mark_complete(state, 13)


def step_dotfiles(state: dict) -> None:
    """Step 14: Dotfiles."""
    console.rule("[bold]Step 14: Dotfiles[/bold]")

    dotfiles_dir = PROJECT_DIR / "dotfiles"
    if not dotfiles_dir.exists():
        console.print("[yellow]dotfiles/ directory not found — skipping.[/yellow]")
        mark_complete(state, 14)
        return

    DOTFILE_MAP = {
        ".zshrc": Path.home() / ".zshrc",
        ".zprofile": Path.home() / ".zprofile",
        ".tmux.conf": Path.home() / ".tmux.conf",
        "nvim": Path.home() / ".config" / "nvim",
    }

    # Remote paths map: src name → destination on Mini
    DOTFILE_REMOTE_MAP = {
        ".zshrc":    "~/.zshrc",
        ".zprofile": "~/.zprofile",
        ".tmux.conf":"~/.tmux.conf",
        "nvim":      "~/.config/nvim",
    }

    available = {k: v for k, v in DOTFILE_REMOTE_MAP.items() if (dotfiles_dir / k).exists()}
    if not available:
        console.print("[dim]No dotfiles found to install.[/dim]")
        mark_complete(state, 14)
        return

    console.print("Dotfiles to install on Mini:")
    for src_name, dest in available.items():
        console.print(f"  {src_name} → {MINI_FQDN}:{dest}")

    if not confirm("\nInstall dotfiles on Mini?", default=True):
        console.print("[dim]Skipped.[/dim]")
        mark_complete(state, 14)
        return

    for src_name, remote_dest in available.items():
        src = dotfiles_dir / src_name
        # Back up existing on Mini
        remote_run(
            f"[ -e {shlex.quote(remote_dest)} ] && "
            f"mv {shlex.quote(remote_dest)} {shlex.quote(remote_dest + '.bak')} 2>/dev/null || true"
        )
        # Ensure parent dir
        parent = remote_dest.rsplit("/", 1)[0] if "/" in remote_dest else "~"
        remote_run(f"mkdir -p {shlex.quote(parent)}")
        # Upload
        remote_upload(src, remote_dest)
        console.print(f"  [green]✓[/green] {src_name} → Mini:{remote_dest}")

    mark_complete(state, 14)


def step_start_stack(state: dict) -> None:
    """Step 15: Start the stack on Mini."""
    console.rule("[bold]Step 15: Start the Stack[/bold]")

    install_dir = state["data"].get("mini_install_dir", "~/yabby")
    scripts_dir = f"{install_dir}/scripts"

    # Pre-create ~/.yabby/state on the Mini for the openclaw-gateway
    # nested mount. docker-compose mounts ~/.yabby read-only at
    # /home/node/.yabby, then mounts the openclaw-data volume on top
    # at .../state. Docker cannot create state/ inside a read-only parent
    # at runtime — it must already exist on the host. Defence in depth:
    # scripts/start.sh also does this.
    remote_run("mkdir -p ~/.yabby/state")

    # v0.6.0: the host-side guard.py dep install is gone. Injection
    # screening now runs inside the prompt-shield container, whose
    # Dockerfile bakes the model into the image at build time. The
    # wizard does not need to install anything on the Mini for
    # screening — `scripts/install-launchd.sh` + `docker compose up`
    # bring up the container with the model already preloaded.
    # See docs/prompt-shield-architecture.md.

    # Install launchd agents on Mini
    console.print("[cyan]Installing launchd agents on Mini...[/cyan]")
    rc = remote_run(
        f"[ -f {scripts_dir}/install-launchd.sh ] && "
        f"bash {scripts_dir}/install-launchd.sh || echo 'install-launchd.sh not found'"
    ).returncode
    if rc != 0:
        console.print("[yellow]launchd install returned non-zero — check output above.[/yellow]")
    else:
        console.print("[green]launchd agents installed.[/green]")

    # Start the stack in a tmux window (may take several minutes on first run)
    console.print("\n[cyan]Starting yabby stack on Mini...[/cyan]")
    console.print("[dim]Running in tmux — first run pulls container images.[/dim]\n")
    rc = tmux_run_job("stack-start", f"bash {scripts_dir}/start.sh")
    if rc != 0:
        console.print(f"[yellow]start.sh exited with code {rc} — check output above.[/yellow]")
    else:
        console.print("[green]Stack started.[/green]")

    # Health check (fast, direct SSH)
    console.print("\n[cyan]Running health check...[/cyan]")
    rc = remote_run(f"bash {scripts_dir}/health-check.sh").returncode
    if rc == 0:
        console.print("[green]Health check passed.[/green]")
    else:
        console.print("[yellow]Some health checks failed — wait a moment and re-run the wizard to retry.[/yellow]")

    # ── Telegram handshake ────────────────────────────────────────────────────
    # The bot cannot send the user messages until the user has sent it at least
    # one message. Poll getUpdates to confirm the handshake happened.
    tg_token = get_secret("TELEGRAM_BOT_TOKEN")
    bot_username = state["data"].get("telegram_bot_username", "your_bot")
    if NON_INTERACTIVE and tg_token:
        console.print(
            "[dim]Non-interactive mode: skipping Telegram handshake polling. "
            "Send the bot a /start manually after setup completes.[/dim]"
        )
    elif tg_token:
        console.print(
            Panel(
                f"Your bot is running. To complete Telegram setup:\n\n"
                f"  1. Open Telegram → find [bold]@{bot_username}[/bold]\n"
                f"     (browser will open)\n"
                f"  2. Send the bot any message or [bold]/start[/bold]\n\n"
                f"This authorises the bot to send you messages (Telegram requirement).\n"
                f"The wizard will wait up to 90 seconds for confirmation.",
                title="Telegram Handshake",
                border_style="yellow",
            )
        )
        open_browser(f"https://t.me/{bot_username}")

        confirmed = False
        with Progress(
            SpinnerColumn(),
            TextColumn("Waiting for Telegram handshake..."),
            TimeElapsedColumn(),
            console=console,
        ) as progress:
            progress.add_task("wait", total=None)
            for _ in range(45):  # 45 × 2s = 90s
                try:
                    resp = httpx.get(
                        f"https://api.telegram.org/bot{tg_token}/getUpdates",
                        params={"limit": 5, "timeout": 1},
                        timeout=5,
                    )
                    data = resp.json()
                    if data.get("ok") and data.get("result"):
                        confirmed = True
                        break
                except Exception:
                    pass
                time.sleep(2)

        if confirmed:
            console.print("[green]Telegram handshake confirmed — bot can now message you.[/green]")
        else:
            console.print(
                "[yellow]No Telegram message received yet — you can send /start to the bot later.[/yellow]"
            )
    else:
        console.print("[dim]Telegram token not in Keychain — skipping handshake.[/dim]")

    mark_complete(state, 15)


def step_backup(state: dict) -> None:
    """Step 16: Restic backup setup."""
    console.rule("[bold]Step 16: Backup Setup[/bold]")

    install_dir = state["data"].get("mini_install_dir", "~/yabby")

    # Detect external volumes on Mini
    console.print("[dim]Detecting external volumes on Mini...[/dim]")
    vols_raw = remote_output(
        "ls /Volumes/ 2>/dev/null | grep -vE '^(Macintosh HD|Preboot|VM|Data|Recovery|Update|\\.)'  || true"
    )
    external_vols = [v.strip() for v in vols_raw.splitlines() if v.strip()]
    backup_dest: str | None = None

    # Non-interactive / resume path: if BACKUP_DEST is already in state
    # (e.g. from the seed file), honour it directly and skip the picker.
    seeded_dest = state["data"].get("backup_dest")
    if seeded_dest:
        backup_dest = seeded_dest
        write_config("BACKUP_DEST", backup_dest)
        console.print(f"[green]Backup destination (from state): {backup_dest}[/green]")
    elif external_vols:
        console.print("External volumes on Mini:")
        for i, vol in enumerate(external_vols):
            size_info = remote_output(f"df -k /Volumes/{shlex.quote(vol)} 2>/dev/null | tail -1 | awk '{{print $4\" KiB free of \"$2\" KiB\"}}'")
            console.print(f"  [{i}] /Volumes/{vol}  {size_info}")

        vol_choice = prompt("Use which volume for backups? (number, or Enter to skip)", default="")
        if vol_choice.isdigit() and int(vol_choice) < len(external_vols):
            chosen = external_vols[int(vol_choice)]
            backup_dest = f"/Volumes/{chosen}/backups/yabby"
            state["data"]["backup_dest"] = backup_dest
            write_config("BACKUP_DEST", backup_dest)
            console.print(f"[green]Backup destination: {backup_dest}[/green]")
        else:
            console.print("[dim]Skipping external volume backup.[/dim]")
    else:
        console.print("[dim]No external volumes detected on Mini.[/dim]")
        custom_dest = prompt(
            "Backup destination path on Mini (or Enter to skip)",
            default="~/yabby-backup",
        )
        if custom_dest.strip():
            backup_dest = custom_dest.strip()
            state["data"]["backup_dest"] = backup_dest
            write_config("BACKUP_DEST", backup_dest)

    if not backup_dest:
        console.print("[dim]Backup setup skipped — configure BACKUP_DEST in ~/.yabby/config later.[/dim]")
        mark_complete(state, 16)
        return

    if not remote_ok("which restic"):
        console.print("[yellow]restic not found on Mini (should have been installed by Brewfile).[/yellow]")
        mark_complete(state, 16)
        return

    # Generate password, store in secrets.env (idempotent).
    existing_restic_pw = get_secret("RESTIC_PASSWORD")
    if existing_restic_pw:
        console.print("[dim]restic password already in secrets.env — reusing.[/dim]")
        restic_password = existing_restic_pw
    else:
        restic_password = run_output(["openssl", "rand", "-hex", "32"])
        store_secret("RESTIC_PASSWORD", restic_password)
        console.print("[green]Restic password generated and stored in secrets.env.[/green]")

    store_remote_secret("RESTIC_PASSWORD", restic_password)

    # Init repo on Mini
    remote_run(f"mkdir -p {shlex.quote(backup_dest)}")
    init_out = remote_output(
        f"RESTIC_PASSWORD={shlex.quote(restic_password)} "
        f"RESTIC_REPOSITORY={shlex.quote(backup_dest)} "
        f"restic init 2>&1 || true"
    )
    if "successfully initialized" in init_out.lower():
        console.print("[green]Restic repository initialised on Mini.[/green]")
    elif "already exists" in init_out.lower():
        console.print("[dim]Restic repository already exists on Mini — reusing.[/dim]")
    else:
        console.print(f"[yellow]restic init output: {init_out[:200]}[/yellow]")

    # Pin the alpine image digest used by backup.sh for Docker volume backups.
    # This closes the supply-chain risk of a poisoned alpine:3.21 tag.
    console.print("  Pinning alpine:3.21 digest for backup container...")
    alpine_digest = remote_output(
        "docker pull alpine:3.21 -q 2>/dev/null; "
        "docker inspect --format '{{index .RepoDigests 0}}' alpine:3.21 2>/dev/null || true"
    )
    if alpine_digest and "@sha256:" in alpine_digest:
        write_config("ALPINE_BACKUP_IMAGE", alpine_digest)
        console.print(f"  [green]alpine pinned: {alpine_digest[:60]}...[/green]")
    else:
        console.print("  [yellow]Could not pin alpine digest — backup.sh will use tag with warning.[/yellow]")

    # First backup in tmux
    console.print("[cyan]Running first backup on Mini...[/cyan]")
    rc = tmux_run_job(
        "restic-backup",
        f"bash {install_dir}/scripts/backup.sh",
    )
    if rc == 0:
        console.print("[green]First backup complete.[/green]")
    else:
        console.print(f"[yellow]Backup exited with code {rc} — check output above.[/yellow]")

    state["data"]["backup_configured"] = True
    mark_complete(state, 16)


def step_harden_ssh(state: dict) -> None:
    """Step 17: Harden SSH on Mini.

    install.sh already created the key (~/.ssh/yabby) and deposited it.
    This step writes the hardened sshd config remotely and disables password auth.
    """
    console.rule("[bold]Step 17: SSH Hardening[/bold]")

    BOOTSTRAP_CONF = "/etc/ssh/sshd_config.d/100-yabby-bootstrap.conf"
    HARDENED_CONF  = "/etc/ssh/sshd_config.d/200-yabby-hardened.conf"

    # Check if already hardened
    if remote_ok(f"test -f {HARDENED_CONF}"):
        console.print("[dim]SSH already hardened on Mini — skipping.[/dim]")
        mark_complete(state, 17)
        return

    if not remote_ok(f"test -f {BOOTSTRAP_CONF}"):
        console.print("[yellow]Bootstrap SSH config not found on Mini — skipping.[/yellow]")
        mark_complete(state, 17)
        return

    # Verify key auth still works (it must — we're talking to Mini right now)
    console.print("[dim]Key auth confirmed (current connection is key-based).[/dim]")

    console.print(Panel(
        "Disabling password auth and applying PQC-hybrid sshd config on Mini.\n\n"
        "KEX preference:\n"
        "  [dim]mlkem768x25519-sha256[/dim]              NIST ML-KEM-768 + X25519 (preferred)\n"
        "  [dim]sntrup761x25519-sha512@openssh.com[/dim]  NTRU Prime + X25519 (fallback)\n"
        "  [dim]curve25519-sha256[/dim]                  X25519 classical (last resort)\n\n"
        "Authentication: ed25519 keys only. Password auth disabled.",
        title="Harden sshd on Mini",
        border_style="yellow",
    ))

    if not confirm("Apply hardened sshd config to Mini?", default=True):
        console.print("[yellow]Skipped. Harden manually before exposing Mini to the internet.[/yellow]")
        mark_complete(state, 17)
        return

    current_user = remote_output("id -un")
    # `id -un` should always return a POSIX-clean username, but this content
    # is going into a privileged sshd_config — refuse if it isn't.
    if not re.fullmatch(r"[A-Za-z0-9._\-]+", current_user):
        console.print(f"[red]Refusing to write sshd AllowUsers: unexpected "
                      f"username from `id -un`: {current_user!r}[/red]")
        return

    hardened_content = textwrap.dedent(f"""\
        # yabby — hardened sshd config
        # Replaces 100-yabby-bootstrap.conf (temporary password auth)
        #
        # Auth
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        PermitRootLogin no
        AllowUsers {current_user}
        PubkeyAuthentication yes
        PubkeyAcceptedAlgorithms ssh-ed25519,sk-ssh-ed25519@openssh.com
        #
        # Key exchange — prefer NIST ML-KEM-768 hybrid, fall back to NTRU Prime hybrid
        KexAlgorithms mlkem768x25519-sha256,sntrup761x25519-sha512@openssh.com,curve25519-sha256,curve25519-sha256@libssh.org
        #
        # Ciphers and MACs — AEAD only, ETM MACs only
        Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com
        MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,umac-128-etm@openssh.com
        #
        # Host key types advertised — ed25519 only
        HostKeyAlgorithms ssh-ed25519
    """)

    with console.status("Writing hardened sshd config on Mini..."):
        remote_write_file(HARDENED_CONF, hardened_content, sudo=True)
        remote_run(f"sudo chmod 644 {HARDENED_CONF}")
        remote_run(f"sudo rm -f {BOOTSTRAP_CONF}")
        remote_run("sudo launchctl kickstart -k system/com.openssh.sshd 2>/dev/null || true")

    console.print("[green]SSH hardened on Mini — password auth disabled.[/green]")
    console.print(
        f"[dim]Connect with: ssh -i {SSH_KEY_PATH} {MINI_USER}@{MINI_FQDN}[/dim]\n"
        f"[dim]Or via alias: ssh {os.environ.get('YABBY_MINI_HOST', 'claw-ts')}[/dim]"
    )
    mark_complete(state, 17)


def _print_ssh_client_config(current_user: str) -> None:
    """Print SSH client config snippet for the MacBook."""
    lan_ip  = local_ip()      or "<mac-mini-lan-ip>"
    ts_ip   = tailscale_ip()  or "<mac-mini-tailscale-ip>"

    # Hybrid PQC KEX preference:
    #   mlkem768x25519-sha256              — NIST ML-KEM-768 + X25519 (OpenSSH 9.8+)
    #   sntrup761x25519-sha512@openssh.com — NTRU Prime + X25519 (OpenSSH 9.0+)
    #   curve25519-sha256                  — X25519 classical fallback
    kex = "mlkem768x25519-sha256,sntrup761x25519-sha512@openssh.com,curve25519-sha256,curve25519-sha256@libssh.org"

    config_block = (
        f"Host claw\n"
        f"    HostName {lan_ip}\n"
        f"    User {current_user}\n"
        f"    IdentityFile ~/.ssh/yabby\n"
        f"    # PQC-hybrid key exchange (degrades gracefully on older OpenSSH)\n"
        f"    KexAlgorithms {kex}\n"
        f"    # Multiplexing: reuse connection for 5 min after last session\n"
        f"    ControlMaster auto\n"
        f"    ControlPath ~/.ssh/cm-%r@%h:%p\n"
        f"    ControlPersist 5m\n"
        f"    # Keep-alives: ping every 60s, drop after 3 missed (3 min)\n"
        f"    ServerAliveInterval 60\n"
        f"    ServerAliveCountMax 3\n"
        f"    Compression yes\n"
        f"    ForwardAgent no\n"
        f"    StrictHostKeyChecking accept-new\n"
        f"\n"
        f"Host claw-ts\n"
        f"    HostName {ts_ip}\n"
        f"    User {current_user}\n"
        f"    IdentityFile ~/.ssh/yabby\n"
        f"    KexAlgorithms {kex}\n"
        f"    ControlMaster auto\n"
        f"    ControlPath ~/.ssh/cm-%r@%h:%p\n"
        f"    ControlPersist 5m\n"
        f"    ServerAliveInterval 60\n"
        f"    ServerAliveCountMax 3\n"
        f"    # No Compression — WireGuard/Tailscale already handles this\n"
        f"    ForwardAgent no\n"
        f"    StrictHostKeyChecking accept-new\n"
    )

    console.print(Panel(
        "[bold]On your MacBook,[/bold] add this to [cyan]~/.ssh/config[/cyan]:\n\n"
        f"[dim]{config_block}[/dim]\n"
        "One-liner to append it (run on MacBook):\n\n"
        "[cyan]cat >> ~/.ssh/config << 'SSHEOF'\n"
        f"{config_block}"
        "SSHEOF[/cyan]\n\n"
        "Then connect with:\n"
        "  [cyan]ssh claw[/cyan]      ← LAN (fast, home only)\n"
        "  [cyan]ssh claw-ts[/cyan]   ← Tailscale (works anywhere)",
        title="MacBook SSH Client Config",
        border_style="cyan",
    ))


def step_blog_setup(state: dict) -> None:
    """Step 20 — Blog Setup: Ghost CMS via Cloudflare Tunnel. Optional — skippable."""
    console.rule("[bold]Step 20 — Blog Setup (optional)[/bold]")

    domain = state["data"].get("domain", "")
    blog_domain = f"blog.{domain}"
    agent_name = state["data"].get("agent_name", "Yabby")
    install_dir = state["data"].get("mini_install_dir", "~/yabby")

    console.print(
        Panel(
            f"[bold]Set up your public blog at https://{blog_domain}[/bold]\n\n"
            "This will:\n"
            f"  1. Authenticate cloudflared using your Cloudflare API token\n"
            f"     (requires Account:Tunnel:Edit in addition to Zone:Read + DNS:Edit)\n"
            f"  2. Create a Cloudflare Tunnel and CNAME for blog.{domain}\n"
            "  3. Deploy Ghost CMS in Docker\n"
            "  4. Configure daily automated posting\n\n"
            "[dim]Uses your existing Cloudflare API token — no browser login required.[/dim]",
            title="Blog Setup",
            border_style="blue",
        )
    )

    # Use the wrapper so non-interactive mode can gate this on GHOST_URL.
    if not confirm("Set up blog now?", default=False):
        console.print("[dim]Skipping blog setup. Run wizard step again later to add it.[/dim]")
        mark_complete(state, 20)
        return

    # ── Step 0.5: Blog title + tagline ───────────────────────────────────────
    # Collected up front so they're in secrets.env by the time ghost-setup.sh
    # runs on the Mini. ghost-setup.sh reads GHOST_BLOG_TITLE at the
    # /authentication/setup call and PUTs both values to /admin/settings/
    # after the API key is minted. Safe to re-run — editing secrets.env and
    # re-running ghost-setup.sh is the supported "update site settings"
    # workflow.
    existing_title = get_secret("GHOST_BLOG_TITLE")
    existing_desc = get_secret("GHOST_BLOG_DESCRIPTION")
    default_title = existing_title or agent_name

    console.print()
    console.print("[bold]Blog title and tagline[/bold]")
    console.print("  [cyan]1[/cyan]) Type them yourself")
    console.print("  [cyan]2[/cyan]) Auto-generate with the local LLM (Qwen3.5)")
    console.print(f"  [cyan]3[/cyan]) Use defaults (title = {default_title!r}, no tagline)")
    choice = prompt("Choose 1/2/3", default="1").strip()

    if choice == "2":
        mlx_model_id = get_secret("MLX_MODEL_ID") or state["data"].get("mlx_model_id") or DEFAULT_MLX_MODEL_ID
        if not mlx_server_running():
            console.print("  [yellow]mlx-vlm.server is not reachable on 127.0.0.1:11435 — "
                          "falling back to manual entry.[/yellow]")
            blog_title = prompt("Blog title", default=default_title)
            blog_description = prompt("Blog tagline (one line)", default=existing_desc)
        else:
            blog_title, blog_description = generate_blog_title_tagline(
                agent_name, domain, model=mlx_model_id,
            )
    elif choice == "3":
        # Defaults = whatever's already seeded/stored, with a title fallback.
        # Never *clears* an existing tagline here — that would silently blow
        # away a seed-provided GHOST_BLOG_DESCRIPTION on non-interactive runs.
        blog_title = default_title
        blog_description = existing_desc
    else:
        blog_title = prompt("Blog title", default=default_title)
        blog_description = prompt("Blog tagline (one line, no trailing period)", default=existing_desc)

    store_secret("GHOST_BLOG_TITLE", blog_title)
    store_secret("GHOST_BLOG_DESCRIPTION", blog_description)
    state["data"]["blog_title"] = blog_title
    state["data"]["blog_description"] = blog_description
    console.print(f"  [green]Title  :[/green] {blog_title}")
    console.print(f"  [green]Tagline:[/green] {blog_description or '(empty)'}")

    # ── Step 1: Load CF API token ────────────────────────────────────────────
    # IMPORTANT: `cloudflared tunnel {list,create,delete}` requires a cert.pem
    # from browser OAuth (`cloudflared tunnel login`) and CANNOT be driven by
    # CLOUDFLARE_API_TOKEN. We therefore manage tunnels entirely via the CF
    # REST API and use `cloudflared tunnel run --token ...` in the Docker
    # container as the runner — that path only needs the tunnel-specific
    # token, no cert.pem, no browser.
    #
    # Token permissions required:
    #   - Zone:Read + Zone:DNS:Edit  (for CNAME)
    #   - Account:Cloudflare Tunnel:Edit  (for tunnel CRUD)
    cf_token = get_secret("CLOUDFLARE_TOKEN")
    if not cf_token:
        console.print("[red]No Cloudflare API token found (CLOUDFLARE_TOKEN).[/red]")
        console.print("[dim]Complete step 6 (Domain Setup) first, or re-run it.[/dim]")
        return

    cf_api = "https://api.cloudflare.com/client/v4"
    cf_headers = {
        "Authorization": f"Bearer {cf_token}",
        "Content-Type": "application/json",
    }

    def cf_call(method: str, path: str, body: dict | None = None) -> dict:
        """Call the CF REST API. Returns parsed JSON or raises on transport error."""
        resp = httpx.request(
            method,
            f"{cf_api}{path}",
            headers=cf_headers,
            json=body,
            timeout=15.0,
        )
        try:
            return resp.json()
        except Exception:
            return {"success": False, "errors": [{"message": f"HTTP {resp.status_code}: {resp.text[:200]}"}]}

    # ── Step 2: Zone lookup + account_id auto-discovery ──────────────────────
    console.print("  Looking up Cloudflare zone...")
    zone_resp = cf_call("GET", f"/zones?name={domain}")
    if not zone_resp.get("success") or not zone_resp.get("result"):
        console.print(f"[red]Zone lookup failed for {domain}[/red]")
        console.print(f"[dim]{zone_resp.get('errors')}[/dim]")
        return
    zone_id = zone_resp["result"][0]["id"]
    account_id = zone_resp["result"][0]["account"]["id"]
    console.print(f"  [green]Zone {zone_id[:16]}... / Account {account_id[:16]}...[/green]")

    # ── Step 3: Create (or reuse) the tunnel via REST API ────────────────────
    # config_src=cloudflare → "remotely managed" tunnel (ingress config
    # served from Cloudflare's side; no tunnel config file needed in-container).
    tunnel_name = "yabby-blog"
    console.print(f"  Creating tunnel '{tunnel_name}'...")

    # Idempotency: check if a tunnel with this name already exists
    existing = cf_call("GET", f"/accounts/{account_id}/cfd_tunnel?name={tunnel_name}&is_deleted=false")
    tunnel_id = ""
    if existing.get("success") and existing.get("result"):
        tunnel_id = existing["result"][0]["id"]
        console.print(f"  [yellow]Tunnel already exists: {tunnel_id[:8]}...[/yellow]")
    else:
        tunnel_secret = base64.b64encode(secrets.token_bytes(32)).decode()
        create_resp = cf_call("POST", f"/accounts/{account_id}/cfd_tunnel", {
            "name": tunnel_name,
            "tunnel_secret": tunnel_secret,
            "config_src": "cloudflare",
        })
        if not create_resp.get("success"):
            console.print(f"[red]Tunnel create failed: {create_resp.get('errors')}[/red]")
            return
        tunnel_id = create_resp["result"]["id"]
        console.print(f"  [green]Tunnel created: {tunnel_id[:8]}...[/green]")

    # ── Step 4: Push ingress config (hostname → origin container) ────────────
    console.print("  Pushing ingress config...")
    ingress_resp = cf_call(
        "PUT",
        f"/accounts/{account_id}/cfd_tunnel/{tunnel_id}/configurations",
        {
            "config": {
                "ingress": [
                    {"hostname": blog_domain, "service": "http://ghost:2368"},
                    {"service": "http_status:404"},
                ],
            },
        },
    )
    if not ingress_resp.get("success"):
        console.print(f"[red]Ingress push failed: {ingress_resp.get('errors')}[/red]")
        return
    console.print(f"  [green]Ingress: {blog_domain} → http://ghost:2368[/green]")

    # ── Step 5: Retrieve runtime token ───────────────────────────────────────
    token_resp = cf_call("GET", f"/accounts/{account_id}/cfd_tunnel/{tunnel_id}/token")
    if not token_resp.get("success") or not token_resp.get("result"):
        console.print(f"[red]Could not retrieve tunnel runtime token: {token_resp.get('errors')}[/red]")
        return
    tunnel_token = token_resp["result"]
    store_secret("CLOUDFLARE_TUNNEL_TOKEN", tunnel_token)
    store_remote_secret("CLOUDFLARE_TUNNEL_TOKEN", tunnel_token)
    console.print(f"  [green]Runtime token ({len(tunnel_token)} chars) stored[/green]")

    # ── Step 6: Create or reuse the CNAME DNS record ─────────────────────────
    console.print(f"  Creating CNAME: {blog_domain} → {tunnel_id[:8]}.cfargotunnel.com...")
    cname_target = f"{tunnel_id}.cfargotunnel.com"
    # Check for an existing record first (idempotent)
    existing_cname = cf_call("GET", f"/zones/{zone_id}/dns_records?name={blog_domain}&type=CNAME")
    if existing_cname.get("success") and existing_cname.get("result"):
        rec = existing_cname["result"][0]
        if rec.get("content") == cname_target and rec.get("proxied") is True:
            console.print(f"  [yellow]CNAME already correct — skipping[/yellow]")
        else:
            # Update in place
            upd = cf_call("PUT", f"/zones/{zone_id}/dns_records/{rec['id']}", {
                "type": "CNAME", "name": blog_domain,
                "content": cname_target, "proxied": True, "ttl": 1,
            })
            if not upd.get("success"):
                console.print(f"[red]CNAME update failed: {upd.get('errors')}[/red]")
                return
            console.print(f"  [green]CNAME updated[/green]")
    else:
        new = cf_call("POST", f"/zones/{zone_id}/dns_records", {
            "type": "CNAME", "name": blog_domain,
            "content": cname_target, "proxied": True, "ttl": 1,
        })
        if not new.get("success"):
            console.print(f"[red]CNAME create failed: {new.get('errors')}[/red]")
            return
        console.print(f"  [green]CNAME created[/green]")

    # ── Step 7: Write GHOST_URL to secrets.env on Mini ───────────────────────
    # blog_domain comes straight from wizard input. Reject anything that
    # isn't a plain hostname so it can't escape the sed expression / the
    # single-quoted echo / the URL.
    if not re.fullmatch(r"[A-Za-z0-9.\-]+", blog_domain):
        console.print(f"[red]Refusing to write GHOST_URL: blog_domain {blog_domain!r} "
                      f"contains characters outside [A-Za-z0-9.-]. Aborting blog setup.[/red]")
        return
    ghost_url = f"https://{blog_domain}"
    quoted_url = shlex.quote(ghost_url)
    remote_run(
        f"grep -q '^GHOST_URL=' ~/.yabby/secrets.env 2>/dev/null && "
        f"sed -i '' {shlex.quote(f's|^GHOST_URL=.*|GHOST_URL={ghost_url}|')} ~/.yabby/secrets.env || "
        f"(umask 077 && echo GHOST_URL={quoted_url} >> ~/.yabby/secrets.env)"
    )
    console.print(f"  [green]GHOST_URL={ghost_url} written to secrets.env[/green]")

    # ── Step 8: Deploy Ghost + cloudflared ───────────────────────────────────
    # Source secrets.env so CLOUDFLARE_TUNNEL_TOKEN and GHOST_URL are in env.
    console.print("  Deploying Ghost and Cloudflare Tunnel containers...")
    rc = tmux_run_job(
        "blog-start",
        f"cd {install_dir} && "
        f"set -a && source ~/.yabby/secrets.env && set +a && "
        f"docker compose -f docker-compose.blog.yml up -d"
    )
    if rc != 0:
        console.print("[red]Blog stack failed to start. Check logs on Mini.[/red]")
        return

    state["data"]["blog_domain"] = blog_domain
    state["data"]["tunnel_id"] = tunnel_id

    # ── Step 9: Headless Ghost setup (owner + Admin API key) ─────────────────
    # Runs scripts/ghost-setup.sh on the Mini. The script creates the owner
    # account via the setup endpoint, mints an admin session cookie via
    # POST /ghost/api/admin/session (requires X-Forwarded-Proto: https and
    # security__staffDeviceVerification=false, both already wired into
    # docker-compose.blog.yml), creates an "yabby" custom integration,
    # and writes GHOST_OWNER_PASSWORD + GHOST_ADMIN_API_KEY to secrets.env.
    # Idempotent: re-runs detect the existing key and verify it instead of
    # recreating.
    console.print("  Provisioning Ghost owner + Admin API key headlessly...")
    rc = tmux_run_job(
        "ghost-setup",
        f"cd {install_dir} && scripts/ghost-setup.sh"
    )
    if rc != 0:
        console.print(
            Panel(
                f"[yellow]Ghost was deployed but the headless setup script failed "
                f"(exit={rc}).[/yellow]\n\n"
                f"Check the log on the Mini:\n"
                f"  [dim]ssh mini tail -50 ~/.yabby/logs/ghost-setup.log[/dim]\n\n"
                f"Fallback (manual): visit https://{blog_domain}/ghost, create your\n"
                f"admin account, then Settings → Integrations → Add custom integration\n"
                f"and append the Admin API key to secrets.env on the Mini:\n"
                f"  [dim]echo \"GHOST_ADMIN_API_KEY='<id>:<secret>'\" \\\n"
                f"    >> ~/.yabby/secrets.env[/dim]",
                title="Blog Ready (manual finish required)",
                border_style="yellow",
            )
        )
        mark_complete(state, 20)
        return

    # ── Step 10: Telegram the admin credentials to the owner ────────────────
    # One-shot delivery so the owner has the login details the moment
    # blog setup completes. The helper can also be re-run on demand.
    console.print("  Delivering admin credentials via Telegram...")
    rc = tmux_run_job(
        "blog-admin-show",
        f"cd {install_dir} && scripts/blog-admin-show.sh"
    )
    delivered = (rc == 0)
    if not delivered:
        console.print(
            "  [yellow]Telegram delivery failed — you can retrieve or resend "
            "the creds any time with `scripts/blog-admin-show.sh`.[/yellow]"
        )

    mark_complete(state, 20)
    console.print(
        Panel(
            f"[bold green]Blog stack deployed and provisioned![/bold green]\n\n"
            f"  URL     : [cyan]https://{blog_domain}[/cyan]\n"
            f"  Admin   : [cyan]https://{blog_domain}/ghost[/cyan]\n"
            f"  Owner   : {agent_name}@{domain}\n"
            f"  Title   : {blog_title}\n"
            f"  Tagline : {blog_description or '(empty — Ghost default)'}\n"
            f"  Ghost   : running (Docker)\n"
            f"  Tunnel  : {tunnel_id[:8]}... connected\n\n"
            f"Owner password and Admin API key have been written to\n"
            f"[dim]~/.yabby/secrets.env[/dim] on the Mini.\n\n"
            + ("[green]Admin login details have been sent to your Telegram.[/green]\n"
               if delivered else
               "[yellow]Admin login details could NOT be sent to Telegram — run\n"
               "[dim]scripts/blog-admin-show.sh[/dim] to retry or use [dim]--stdout[/dim].[/yellow]\n")
            + "\nTo change the title or tagline later: edit GHOST_BLOG_TITLE /\n"
              "GHOST_BLOG_DESCRIPTION in secrets.env and re-run [dim]scripts/ghost-setup.sh[/dim].",
            title="Blog Ready",
            border_style="green",
        )
    )


# ---------------------------------------------------------------------------
# Native OpenClaw cron registration
# ---------------------------------------------------------------------------
#
# Replaces the old launchd+agent-exec.sh pattern for LLM-invoking scheduled
# jobs. Each job runs in an isolated session (`--session isolated
# --light-context`) so the main heartbeat session no longer accumulates
# scheduled-turn history — that was the root cause of the 565 KB session
# JSONL file we hit in the dogfood install.
#
# The `docker exec ... node dist/index.js cron add` command runs on the Mini,
# reaches the gateway container's CLI, and writes to ~/.openclaw/cron/jobs.json
# inside the container (persisted via the openclaw-data volume). All jobs
# deliver their summary back to Telegram via the announce path.

OPENCLAW_CONTAINER = "yabby-openclaw-gateway-1"

CRON_JOBS: list[dict[str, str]] = [
    # News digest: moved to launchd (com.yabby.news-digest) in v0.7.9.
    # Complex multi-step generation (fetch feeds → build prompt → LLM call →
    # Telegram delivery) works better as a host-side script than an agent turn.
    # Qwen3.5 9B can't reliably chain tool calls for this workflow.
    # Daily news roundup: moved to launchd (com.yabby.daily-blog) in v0.7.6.
    # Needs python3 + mlx-vlm which the slim gateway container lacks.
    {
        # All paths use /home/node/.openclaw/ — that's where ~/.yabby/ is
        # bind-mounted inside the gateway container. Using ~ or ~/.yabby/
        # will fail because $HOME=/home/node inside the container.
        "name": "Email prioritize",
        "schedule": "*/5 * * * *",
        "message": (
            "Check for new emails. Use exec to run: "
            "ls /home/node/.openclaw/inbox/new/ "
            "— if empty, say 'No new emails' and stop. "
            "If files exist, use exec to run: "
            "head -50 /home/node/.openclaw/inbox/new/* "
            "— read the headers. Classify each as "
            "action-required, FYI, or noise. "
            "Then use exec to run: "
            "mv /home/node/.openclaw/inbox/new/* /home/node/.openclaw/inbox/cur/ "
            "— this marks them as processed so they aren't re-read. "
            "Report: count by class, subjects of action-required items. "
            "Keep under 500 characters."
        ),
    },
    # RSS summarize: removed in v0.7.9. Covered by news-digest.sh (launchd)
    # which already fetches and summarises the same feed data.
    {
        "name": "Calendar summary",
        "schedule": "55 7 * * *",
        "message": (
            "Read today's calendar events. Use exec to check Radicale "
            "at http://radicale:5232/. If not reachable or no events, "
            "say: No calendar events today. Otherwise summarise and "
            "flag anything starting within 2 hours."
        ),
    },
    # Wiki compile: moved to launchd (com.yabby.wiki-compile) in v0.7.9.
    # Calls mlx-vlm directly for multi-turn page generation. Needs python3.
    # Advisory check: moved to launchd (com.yabby.check-advisories) in v0.7.6.
    # Needs python3 which the slim gateway container lacks. The launchd job
    # Telegrams per-advisory alerts directly and writes results to
    # ~/.yabby/tool-results/advisories/ for agent consumption.
    # Container vuln scan: moved to launchd (com.yabby.scan-images) in v0.7.6.
    # Needs grype/yq/jq/docker which aren't in any container. The launchd
    # job Telegrams delta alerts directly and writes structured results to
    # ~/.yabby/tool-results/grype/ for agent consumption.
    {
        # Agent-side vuln scan reader. Reads the latest results JSON
        # written by the host-side launchd job (com.yabby.scan-images)
        # and summarises for the operator. No exec needed — just read.
        "name": "Container vuln scan",
        "schedule": "0 4 * * *",
        "message": (
            "Read the latest container vulnerability scan results from "
            "~/.yabby/tool-results/grype/. Use your `read` tool to read "
            "the most recent JSON file. Summarise: total criticals, "
            "new vs resolved delta, and whether any action is needed. "
            "If the file says status=skipped, report that grype is not "
            "installed. Keep response under 300 characters."
        ),
    },
    {
        # Agent-side image update reader. Reads results from the host-side
        # check-image-updates.sh (launchd, runs at 04:00) and cross-references
        # with the latest grype scan results to recommend updates.
        "name": "Image update check",
        "schedule": "0 5 * * *",
        "message": (
            "Read today's image update check from "
            "~/.yabby/tool-results/image-updates/ and the latest grype "
            "scan from ~/.yabby/tool-results/grype/. Use your `read` tool. "
            "Cross-reference: for each image with an upstream update, check "
            "if the grype scan shows critical vulnerabilities for that image. "
            "Report to the operator: (a) which updates would resolve known "
            "critical CVEs, (b) total images with updates available, "
            "(c) recommend running scripts/update.sh if critical fixes exist. "
            "If no updates or no results files, say so. "
            "Keep response under 500 characters."
        ),
    },
]


def _register_cron(
    name: str,
    schedule: str,
    message: str,
) -> int:
    """Register an isolated-session cron job via the openclaw gateway CLI.

    Runs on the Mini. Sources secrets.env first so TELEGRAM_USER_ID and TZ
    are available for the --tz / --to flags. Returns the remote exit code.

    Note: openclaw 2026.3.24 removed the `--tools` CLI flag. Tool
    allowlisting for cron-triggered agent turns now follows the
    agent's global `tools.allow` / `tools.deny` config in openclaw.json
    rather than being per-job. The previous per-job override was never
    doing anything load-bearing anyway — every cron entry in this file
    was passing the same full allowlist that matches the agent's
    global default.
    """
    inner = (
        f"node dist/index.js cron add "
        f"--name {shlex.quote(name)} "
        f"--cron {shlex.quote(schedule)} "
        f'--tz "${{TZ:-UTC}}" '
        f"--session isolated "
        f"--light-context "
        f"--message {shlex.quote(message)} "
        f"--announce --channel telegram "
        f'--to "${{TELEGRAM_USER_ID}}"'
    )
    remote_cmd = (
        f"set -a && source ~/.yabby/secrets.env && set +a && "
        f"docker exec -e TZ -e TELEGRAM_USER_ID {OPENCLAW_CONTAINER} "
        f"sh -lc {shlex.quote(inner)}"
    )
    return remote_run(remote_cmd).returncode


def step_register_cron_jobs(state: dict) -> None:
    """Step 21: Register native OpenClaw cron jobs (LLM scheduled tasks).

    Replaces the legacy launchd plists that called agent-exec.sh. Uses
    `openclaw cron add --session isolated --light-context` so each run is
    its own session and doesn't bloat the main heartbeat session.
    """
    console.rule("[bold]Step 21: Register OpenClaw Cron Jobs[/bold]")

    # Quick sanity: gateway must be running for `docker exec` to work.
    rc = remote_run(
        f"docker inspect -f '{{{{.State.Running}}}}' {OPENCLAW_CONTAINER} 2>/dev/null | "
        f"grep -q true"
    ).returncode
    if rc != 0:
        console.print(
            f"[yellow]Gateway container ({OPENCLAW_CONTAINER}) is not running — "
            f"skipping cron registration. Re-run the wizard after `scripts/start.sh`.[/yellow]"
        )
        return

    # Re-running this step creates duplicate jobs because cron add doesn't
    # dedupe by name. Best-effort cleanup: parse `cron list --json` with the
    # gateway's own node runtime and remove any prior jobs whose names match
    # ours. Failures here are non-fatal — `cron add` below will still proceed
    # and the user can remove duplicates manually via `openclaw cron list`.
    console.print("[cyan]Clearing any previously registered yabby cron jobs...[/cyan]")
    cleanup_js = (
        "let d='';"
        "process.stdin.on('data',c=>d+=c).on('end',()=>{"
        "const names=new Set(["
        "'News digest','Blog post','Daily news roundup',"
        "'Email prioritize','RSS summarize','Calendar summary',"
        "'Wiki compile','Advisory check','Container vuln scan',"
        "'Image update check'"
        "]);"
        "try{const j=JSON.parse(d);const arr=Array.isArray(j)?j:(j.jobs||[]);"
        "arr.forEach(x=>{if(names.has(x.name))console.log(x.id);});}"
        "catch(e){}"
        "});"
    )
    cleanup_inner = (
        f"node dist/index.js cron list --json 2>/dev/null "
        f"| node -e {shlex.quote(cleanup_js)} "
        f"| xargs -r -I{{}} node dist/index.js cron remove {{}} 2>/dev/null || true"
    )
    remote_run(
        f"docker exec {OPENCLAW_CONTAINER} sh -lc {shlex.quote(cleanup_inner)}"
    )

    failed: list[str] = []
    for job in CRON_JOBS:
        console.print(f"  [cyan]Registering[/cyan] {job['name']} ({job['schedule']})")
        rc = _register_cron(job["name"], job["schedule"], job["message"])
        if rc != 0:
            console.print(f"    [yellow]failed (exit {rc})[/yellow]")
            failed.append(job["name"])

    if failed:
        console.print(
            f"[yellow]Some cron jobs failed to register: {', '.join(failed)}. "
            f"Check `openclaw cron list` inside the gateway container.[/yellow]"
        )
    else:
        console.print("[green]All OpenClaw cron jobs registered.[/green]")

    mark_complete(state, 21)


def step_setup_email(state: dict) -> None:
    """Step 22: Send device-agnostic setup email to the owner."""
    console.rule("[bold]Step 22: Setup Email[/bold]")

    if not state["data"].get("resend_enabled"):
        console.print("[dim]Resend not configured — skipping setup email.[/dim]")
        mark_complete(state, 22)
        return

    resend_key = get_secret("RESEND_API_KEY")
    if not resend_key:
        console.print("[yellow]RESEND_API_KEY not in secrets.env — skipping setup email.[/yellow]")
        mark_complete(state, 22)
        return

    owner_email = state["data"].get("owner_email", "")
    if not owner_email:
        console.print("[yellow]Owner email not set — skipping setup email.[/yellow]")
        mark_complete(state, 22)
        return

    agent_name    = state["data"].get("agent_name", "your agent")
    assistant_email = state["data"].get("assistant_email", "")
    bot_username  = state["data"].get("telegram_bot_username", "")
    ts_fqdn       = tailscale_hostname() or "your-mini-tailscale-hostname"
    ts_ip         = tailscale_ip()
    mini_user     = MINI_USER or remote_output("id -un")
    exit_node     = state["data"].get("tailscale_exit_node", False)

    ssh_line      = f"ssh {mini_user}@{ts_fqdn}"
    vnc_line      = f"vnc://{ts_fqdn}"

    html = f"""<!DOCTYPE html>
<html>
<head><meta charset="utf-8">
<style>
  body {{ font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif;
         max-width: 640px; margin: 40px auto; color: #1a1a1a; line-height: 1.6; }}
  h1   {{ color: #0a7ea4; }}
  h2   {{ color: #333; margin-top: 2em; border-bottom: 1px solid #eee; padding-bottom: .3em; }}
  code {{ background: #f4f4f4; padding: 2px 6px; border-radius: 4px;
          font-family: 'Menlo', 'Consolas', monospace; font-size: .9em; }}
  pre  {{ background: #f4f4f4; padding: 12px 16px; border-radius: 6px; overflow-x: auto;
          font-family: 'Menlo', 'Consolas', monospace; font-size: .85em; }}
  .tip {{ background: #fffbea; border-left: 4px solid #f59e0b; padding: 12px 16px;
          border-radius: 0 6px 6px 0; margin: 1.5em 0; }}
  .ok  {{ color: #16a34a; font-weight: bold; }}
</style>
</head>
<body>
<h1>&#x1F916; {agent_name} is ready</h1>
<p>Setup is complete. <strong>{agent_name}</strong> is running on your Mac Mini
and is ready to use from any of your devices.</p>

<h2>&#x1F4AC; Primary access — Telegram</h2>
<p>The easiest way to interact is via Telegram, which works on every phone,
tablet, and computer:</p>
<ol>
  <li>Install <a href="https://telegram.org">Telegram</a> on any device.</li>
  <li>Search for <strong>@{bot_username}</strong> and send a message.</li>
</ol>
<p>No VPN or special network setup needed — Telegram works from anywhere.</p>

<h2>&#x1F510; Network access — Tailscale</h2>
<p>For direct access to the Mini (screen sharing, SSH, web UIs) you need
<a href="https://tailscale.com/download">Tailscale</a> installed on that device.
Tailscale creates an encrypted peer-to-peer link; your Mini never needs a
public IP or open ports.</p>
<ol>
  <li>Download Tailscale for your device:
    <ul>
      <li><strong>iPhone / iPad:</strong> App Store → Tailscale</li>
      <li><strong>Android:</strong> Play Store → Tailscale</li>
      <li><strong>macOS:</strong> App Store or <a href="https://tailscale.com/download/mac">tailscale.com/download/mac</a></li>
      <li><strong>Windows:</strong> <a href="https://tailscale.com/download/windows">tailscale.com/download/windows</a></li>
      <li><strong>Linux:</strong> <a href="https://tailscale.com/download/linux">tailscale.com/download/linux</a></li>
      <li><strong>ChromeOS:</strong> Play Store → Tailscale</li>
    </ul>
  </li>
  <li>Sign in with the <strong>same Tailscale account</strong> used during setup.</li>
  <li>Your Mini (<code>{ts_fqdn}</code> / <code>{ts_ip}</code>) will appear in the device list.</li>
</ol>
{"<p><strong>Exit node:</strong> You approved this Mini as a Tailscale exit node. On each device you can route all traffic through it: Settings → Use exit node → " + ts_fqdn + ".</p>" if exit_node else ""}

<h2>&#x1F5A5; Screen sharing (any OS)</h2>
<p>Connect to the Mini&rsquo;s screen over Tailscale using any VNC client:</p>
<ul>
  <li><strong>macOS:</strong> Finder → Go → Connect to Server → <code>{vnc_line}</code>
      (or press <kbd>&#x2318;K</kbd> in Finder)</li>
  <li><strong>Windows / Linux:</strong> Any VNC viewer (TigerVNC, RealVNC, etc.)
      → host <code>{ts_fqdn}</code> port <code>5900</code></li>
  <li><strong>iOS / iPadOS:</strong> Jump Desktop, Screens, or similar → <code>{ts_fqdn}</code></li>
  <li><strong>Android:</strong> bVNC, RealVNC Viewer → <code>{ts_fqdn}</code></li>
</ul>
<p>Credentials are the Mac Mini user account password.</p>

<h2>&#x1F4BB; SSH access (optional, technical users)</h2>
<p>Once you&rsquo;re on Tailscale, SSH works from any platform:</p>
<pre>ssh {ssh_line}</pre>
<p>The Mini has password auth enabled (protected by Tailscale&rsquo;s network layer).
To harden it with key-only auth:</p>
<ol>
  <li>On your laptop, generate a key if you don&rsquo;t have one:
    <pre>ssh-keygen -t ed25519</pre></li>
  <li>Copy it to the Mini:
    <pre>ssh-copy-id {mini_user}@{ts_fqdn}</pre></li>
  <li>Edit <code>/etc/ssh/sshd_config.d/100-yabby.conf</code> on the Mini:
    change <code>PasswordAuthentication yes</code> → <code>no</code></li>
  <li>Restart sshd:
    <pre>sudo launchctl kickstart -k system/com.openssh.sshd</pre></li>
</ol>

{"<h2>&#x1F4E7; Email forwarding</h2><p>Forward your personal inbox to <code>" + assistant_email + "</code> so " + agent_name + " can triage your email and alert you to important messages via Telegram.</p>" if assistant_email else ""}

<div class="tip">
  <strong>Hardware tip:</strong> Once you&rsquo;ve confirmed access over Tailscale,
  unplug the keyboard and display and put the Mini in a cupboard.
  Pick up a <strong>dummy HDMI plug</strong> (search that term, ~US$10) and plug
  it into the HDMI port — without one, macOS reduces GPU clock speeds when no
  display is connected, which slows down your AI models.
</div>

<p style="color:#888;font-size:.85em;margin-top:3em">
  Sent by {agent_name} &bull; {ts_fqdn}
</p>
</body>
</html>"""

    console.print(f"[cyan]Sending setup email to {owner_email}...[/cyan]")
    try:
        r = httpx.post(
            "https://api.resend.com/emails",
            headers={"Authorization": f"Bearer {resend_key}"},
            json={
                "from": assistant_email or f"noreply@{state['data'].get('domain', 'example.com')}",
                "to": owner_email,
                "subject": f"Your {agent_name} is ready — connection instructions",
                "html": html,
            },
            timeout=15,
        )
        if r.status_code in (200, 201):
            console.print(f"[green]Setup email sent to {owner_email}[/green]")
        else:
            console.print(
                f"[yellow]Setup email failed (HTTP {r.status_code}: {r.text[:200]}) "
                f"— check Resend dashboard.[/yellow]"
            )
    except Exception as exc:
        console.print(f"[yellow]Setup email could not be sent: {exc}[/yellow]")

    mark_complete(state, 22)


def step_done(state: dict) -> None:
    """Step 18: Final summary."""
    console.rule("[bold]Step 18: Setup Complete[/bold]")

    domain = state["data"].get("domain", "your-domain.com")
    bot_username = state["data"].get("telegram_bot_username", "your_bot")
    owner_email  = state["data"].get("owner_email", "")
    dozzle_ts = state["data"].get("dozzle_ts_url", "")
    exit_node = state["data"].get("tailscale_exit_node", False)
    ts_hostname = tailscale_hostname() or "your-tailscale-hostname"

    lines = [
        "[bold green]yabby is running![/bold green]",
        "",
        "[bold]Access:[/bold]",
        "  Dozzle (local):    http://127.0.0.1:9999",
    ]
    if dozzle_ts:
        lines.append(f"  Dozzle (Tailscale): {dozzle_ts}")
    elif exit_node:
        lines.append(f"  Dozzle (Tailscale): https://{ts_hostname}:9999")
    lines += [
        f"  Agent chat:        Telegram @{bot_username}",
        f"  mlx-lm (tool):    http://127.0.0.1:11435 (loopback only)",
        f"  mlx-lm (reason):  http://127.0.0.1:11436 (loopback only)",
        f"  SearXNG:           http://127.0.0.1:8888",
        "",
        "[bold]Useful commands:[/bold]",
        "  yabby-health    →  scripts/health-check.sh",
        "  yabby-logs      →  docker compose logs -f (or Dozzle at :9999)",
        "  yabby-backup    →  scripts/backup.sh",
        "",
        "[bold]Next steps:[/bold]",
        f"  • Set up email forwarding to {state['data'].get('assistant_email', 'assistant@' + domain)} if not done",
    ]
    if owner_email:
        lines.append(
            f"  • Check {owner_email} — setup instructions emailed with Tailscale/VNC/SSH steps"
        )
    else:
        lines.append("  • Install Tailscale on your other devices (tailscale.com/download)")
    if exit_node:
        lines += [
            "  • On each device: Settings → Use exit node → this Mac",
            "  • Approve exit node at: https://login.tailscale.com/admin/machines",
        ]
    lines += [
        "  • Specialist nodes: see docs/specialist-nodes.md",
        "  • Tip: plug in a dummy HDMI adapter and unplug your display",
    ]

    console.print(Panel("\n".join(lines), title="Setup Complete", border_style="green"))
    mark_complete(state, 18)


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

STEPS = [
    (0,  "Welcome",                  step_welcome),
    (1,  "System Check",             step_system_check),
    (2,  "Install Directory",        step_install_dir),
    (3,  "mlx-vlm + Model",          step_mlx_model),
    # Agent name comes BEFORE domain+email so the email local-part can be
    # slugified from the name the user just picked (e.g. "Mac Mini"
    # → mac_mini@example.com). Both steps keep their original IDs
    # (19 / 4) — the ID is just a state key, the list order decides when
    # each step runs.
    (19, "Agent Name",               step_agent_name),
    (4,  "Domain & Email",           step_domain_email),
    (5,  "DNS Setup",                step_cloudflare_dns),
    (6,  "Resend Email",              step_resend),
    (7,  "Telegram",                 step_telegram),
    (8,  "Calendars",                step_calendars),
    (9,  "Email Forwarding",         step_email_forwarding),
    (10, "Generate Configs",         step_generate_configs),
    (11, "Tailscale",                step_tailscale),
    (12, "Pin Docker Images",        step_pin_images),
    (13, "macOS Defaults",           step_macos_defaults),
    (14, "Dotfiles",                 step_dotfiles),
    (15, "Start Stack",              step_start_stack),
    (20, "Blog Setup",               step_blog_setup),
    (16, "Backup Setup",             step_backup),
    (17, "SSH Hardening",            step_harden_ssh),
    (21, "OpenClaw Cron Jobs",       step_register_cron_jobs),
    (22, "Setup Email",              step_setup_email),
    (18, "Done",                     step_done),
]


# ---------------------------------------------------------------------------
# Specialist mode
# ---------------------------------------------------------------------------

SPECIALIST_STEPS = [
    (0,  "Welcome",         step_welcome),
    (1,  "System Check",    step_system_check),
    (2,  "Install Dir",     step_install_dir),
    (11, "Tailscale",       step_tailscale),
    (15, "Start Stack",     step_start_stack),
    (18, "Done",            step_done),
]


def _load_specialist_config(state: dict, config_path: str) -> None:
    """Load specialist env file into os.environ and state. Called before any specialist step."""
    p = Path(config_path)
    if not p.exists():
        console.print(f"[red]Specialist config not found: {config_path}[/red]")
        sys.exit(1)
    for line in p.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if "=" in line:
            key, _, val = line.partition("=")
            os.environ.setdefault(key.strip(), val.strip())
            state["data"][key.strip().lower()] = val.strip()
    required = ["SPECIALIST_NAME", "PRIMARY_TAILSCALE_FQDN", "OPENCLAW_GATEWAY_TOKEN"]
    missing = [k for k in required if not os.environ.get(k)]
    if missing:
        console.print(f"[red]Missing required specialist config keys: {', '.join(missing)}[/red]")
        sys.exit(1)


# ── Specialist-local steps (run on the RPi itself, not via SSH) ───────────────

def step_specialist_system_check(state: dict) -> None:
    """Verify local hardware meets specialist requirements."""
    console.rule("[bold]Specialist — System Check[/bold]")

    arch = subprocess.run(["uname", "-m"], capture_output=True, text=True).stdout.strip()
    console.print(f"  Architecture : {arch}")

    ram_kb = 0
    try:
        for line in Path("/proc/meminfo").read_text().splitlines():
            if line.startswith("MemTotal:"):
                ram_kb = int(line.split()[1])
                break
    except Exception:
        pass
    ram_gb = ram_kb / 1024 / 1024
    console.print(f"  RAM          : {ram_gb:.1f} GB")
    if ram_gb < 3.5:
        console.print("[yellow]  Warning: < 4 GB RAM — small model inference may be very slow[/yellow]")

    disk = shutil.disk_usage("/")
    disk_free_gb = disk.free / 1024 ** 3
    console.print(f"  Disk free    : {disk_free_gb:.1f} GB")
    if disk_free_gb < 8:
        console.print("[yellow]  Warning: < 8 GB free disk — model storage may fail[/yellow]")

    docker_ok = subprocess.run(["docker", "info"], capture_output=True).returncode == 0
    if docker_ok:
        console.print("  Docker       : [green]running[/green]")
    else:
        console.print("  Docker       : [red]NOT running — check Docker Engine install[/red]")
        sys.exit(1)

    mark_complete(state, 101)


def step_specialist_write_config(state: dict) -> None:
    """Write ~/.yabby/config and openclaw.json for the specialist node."""
    console.rule("[bold]Specialist — Writing Config[/bold]")

    specialist_name = os.environ.get("SPECIALIST_NAME", "specialist")
    primary_fqdn    = os.environ.get("PRIMARY_TAILSCALE_FQDN", "")
    tz              = os.environ.get("SPECIALIST_TZ", "UTC")

    CONFIG_DIR.mkdir(parents=True, exist_ok=True)

    # ~/.yabby/config — sourced by start.sh / health-check.sh equivalents
    config_content = textwrap.dedent(f"""\
        # yabby specialist config — generated by wizard.py --specialist
        SPECIALIST_MODE=true
        SPECIALIST_NAME={specialist_name}
        PRIMARY_TAILSCALE_FQDN={primary_fqdn}
        OPENCLAW_TIMEZONE={tz}
    """)
    config_file = CONFIG_DIR / "config"
    config_file.write_text(config_content)
    console.print(f"  Written: {config_file}")

    # ~/.yabby/openclaw.json — mounted read-only into the gateway container.
    # Uses the local Ollama sidecar (http://ollama:11434/v1).
    # No Radicale / SearXNG / Resend — specialist nodes don't run those services;
    # they escalate to the primary Mac Mini over Tailscale when they need them.
    # Sandbox disabled: no docker-in-docker on RPi hardware.
    openclaw_json = textwrap.dedent("""\
        {
          "provider": {
            "type": "ollama",
            "model": "specialist",
            "baseURL": "http://ollama:11434/v1",
            "options": { "stream": true }
          },
          "auth": { "enabled": true, "token": "${OPENCLAW_GATEWAY_TOKEN}" },
          "websocket": {
            "originValidation": true,
            "allowedOrigins": ["http://localhost:*", "http://127.0.0.1:*"]
          },
          "sandbox": { "mode": "disabled" },
          "tools": {
            "default": "deny",
            "allow": ["bash", "read", "write", "edit", "sessions_list", "sessions_history"],
            "deny": ["browser", "canvas", "nodes", "cron", "discord", "gateway", "skill_install", "exec"]
          },
          "heartbeat": {
            "enabled": true,
            "interval": "30m",
            "schedule": "08:00-22:00 ${OPENCLAW_TIMEZONE}",
            "target": "last"
          },
          "memory": { "enabled": true, "compaction": true, "flushInterval": "24h" },
          "channels": {
            "telegram": {
              "enabled": true,
              "token": "${TELEGRAM_BOT_TOKEN}",
              "dmPolicy": "allowlist",
              "allowedUsers": ["${TELEGRAM_USER_ID}"]
            }
          },
          "logging": { "level": "info", "format": "json" }
        }
    """)
    oc_path = CONFIG_DIR / "openclaw.json"
    oc_path.write_text(openclaw_json)
    console.print(f"  Written: {oc_path}")

    mark_complete(state, 102)


def step_specialist_deploy(state: dict) -> None:
    """Pull the local small model and start the specialist Docker stack."""
    console.rule("[bold]Specialist — Deploy Stack[/bold]")

    repo_dir     = Path(__file__).parent.parent
    compose_file = repo_dir / "docker-compose.specialist.yml"
    if not compose_file.exists():
        console.print(f"[red]docker-compose.specialist.yml not found at {repo_dir}[/red]")
        sys.exit(1)

    # Detect the right model for this hardware (Pi5 8GB → 3b, Pi4 → 1b, <4GB → tinyllama)
    detect_script = repo_dir / "scripts" / "detect-model-specialist.sh"
    if detect_script.exists():
        base_model = subprocess.run(
            ["bash", str(detect_script)], capture_output=True, text=True
        ).stdout.strip() or "llama3.2:3b"
    else:
        base_model = "llama3.2:3b"
    console.print(f"  Hardware model selection: [cyan]{base_model}[/cyan]")

    # Pin the detected base into Modelfile.specialist so update-specialist.sh
    # also uses the right model on subsequent updates.
    modelfile = repo_dir / "configs" / "Modelfile.specialist"
    if modelfile.exists():
        content = modelfile.read_text()
        updated = re.sub(r"^FROM .*$", f"FROM {base_model}", content, flags=re.MULTILINE)
        if updated != content:
            modelfile.write_text(updated)
            console.print(f"  Updated Modelfile.specialist base → {base_model}")

    # Bring up Ollama sidecar first so we can pull the model before the gateway starts.
    console.print("  Starting Ollama sidecar...")
    subprocess.run(
        ["docker", "compose", "-f", str(compose_file), "up", "-d", "ollama"],
        check=True,
    )

    console.print("  Waiting for Ollama API (up to 60s)...")
    for i in range(30):
        r = subprocess.run(
            ["docker", "compose", "-f", str(compose_file), "exec", "-T", "ollama",
             "curl", "-sf", "http://127.0.0.1:11434/api/version"],
            capture_output=True,
        )
        if r.returncode == 0:
            break
        if i == 29:
            console.print("[red]  Ollama sidecar did not respond after 60s[/red]")
            sys.exit(1)
        time.sleep(2)
    console.print("  [green]Ollama API ready[/green]")

    # Create the specialist model: use Modelfile.specialist for the custom system prompt,
    # fall back to tagging the raw base model as 'specialist'.
    if modelfile.exists():
        console.print(f"  Creating 'specialist' model from Modelfile.specialist ({base_model})...")
        subprocess.run(
            ["docker", "compose", "-f", str(compose_file), "exec", "-T", "ollama",
             "ollama", "create", "specialist", "-f", "/modelfiles/Modelfile.specialist"],
            check=True,
        )
    else:
        console.print(f"  Pulling {base_model}...")
        subprocess.run(
            ["docker", "compose", "-f", str(compose_file), "exec", "-T", "ollama",
             "ollama", "pull", base_model],
            check=True,
        )
        # Tag as 'specialist' so openclaw.json model name is stable across hardware tiers
        subprocess.run(
            ["docker", "compose", "-f", str(compose_file), "exec", "-T", "ollama",
             "ollama", "cp", base_model, "specialist"],
            check=True,
        )

    console.print("  Starting full specialist stack...")
    subprocess.run(
        ["docker", "compose", "-f", str(compose_file), "up", "-d"],
        check=True,
    )
    console.print("[green]  Stack started.[/green]")
    mark_complete(state, 103)


def step_specialist_tailscale_serve(state: dict) -> None:
    """Expose the specialist gateway on the tailnet via tailscale serve."""
    console.rule("[bold]Specialist — Tailscale Serve[/bold]")
    if not shutil.which("tailscale"):
        console.print("[yellow]  tailscale not on PATH — skipping[/yellow]")
        mark_complete(state, 104)
        return
    r = subprocess.run(
        ["tailscale", "serve", "--bg", "http://127.0.0.1:18789"],
        capture_output=True,
        text=True,
    )
    if r.returncode == 0:
        console.print("  [green]Gateway exposed on tailnet via tailscale serve[/green]")
    else:
        console.print(f"  [yellow]tailscale serve warning: {r.stderr.strip()}[/yellow]")
    mark_complete(state, 104)


def step_specialist_done(state: dict) -> None:
    """Print specialist setup summary."""
    specialist_name = os.environ.get("SPECIALIST_NAME", "specialist")
    primary_fqdn    = os.environ.get("PRIMARY_TAILSCALE_FQDN", "?")
    ts_ip = "?"
    if shutil.which("tailscale"):
        lines = subprocess.run(
            ["tailscale", "ip", "-4"], capture_output=True, text=True
        ).stdout.strip().splitlines()
        ts_ip = lines[0] if lines else "?"

    console.print(
        Panel(
            "[bold green]Specialist setup complete![/bold green]\n\n"
            f"  Name          : [cyan]{specialist_name}[/cyan]\n"
            f"  Tailscale IP  : [cyan]{ts_ip}[/cyan]\n"
            f"  Primary Mini  : [cyan]{primary_fqdn}[/cyan]\n\n"
            "Next steps on the primary Mac Mini:\n"
            "  1. Register this specialist in openclaw.json sessions config\n"
            f"  2. Health check: curl http://{ts_ip}:18789/healthz\n"
            "  3. Restart primary gateway to load new config\n\n"
            "Attach to logs:\n"
            f"  ssh pi@{ts_ip} 'docker compose -f yabby/docker-compose.specialist.yml logs -f'",
            title="[green]Specialist Ready[/green]",
            border_style="green",
        )
    )
    mark_complete(state, 105)


def run_specialist(config_path: str) -> None:
    """Non-interactive specialist setup — driven by provision-specialist.sh config.

    Runs entirely on the local device (RPi5/RPi4). Never calls remote_* helpers.
    """
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    state = load_state()

    console.print(
        Panel(
            "[bold cyan]yabby Specialist Setup[/bold cyan]\n\n"
            "Configuring this device as a specialist sub-agent.\n"
            "Config sourced from: " + config_path,
            title="Specialist Mode",
            border_style="cyan",
        )
    )

    _load_specialist_config(state, config_path)
    console.print(f"  [green]Config loaded.[/green]  "
                  f"Name: {os.environ.get('SPECIALIST_NAME')}  "
                  f"Primary: {os.environ.get('PRIMARY_TAILSCALE_FQDN')}")

    steps = [
        (101, "System Check",     step_specialist_system_check),
        (102, "Write Config",     step_specialist_write_config),
        (103, "Deploy Stack",     step_specialist_deploy),
        (104, "Tailscale Serve",  step_specialist_tailscale_serve),
        (105, "Done",             step_specialist_done),
    ]

    try:
        for step_num, step_name, step_fn in steps:
            if is_complete(state, step_num):
                console.print(f"[dim]Step {step_num} ({step_name}): already complete — skipping.[/dim]")
                continue
            step_fn(state)
    except KeyboardInterrupt:
        console.print("\n\n[yellow]Specialist setup interrupted. Progress saved.[/yellow]")
        sys.exit(1)
    except Exception as exc:
        console.print(f"\n[red]Error in specialist setup: {exc}[/red]")
        console.print_exception()
        sys.exit(1)


def _ni_prime_answers(state: dict[str, Any]) -> None:
    """Populate NI_ANSWERS / NI_CONFIRMS for the non-interactive run.

    Called AFTER seed_config_to_state + apply_seed_secrets, so secrets.env
    and state["data"] are already populated. The lookups are substring
    matches against the live prompt labels — keep this list in sync with
    the step_* functions if you ever add / rename a prompt.
    """
    assert SEED is not None  # guarded by the caller

    def from_secret(key: str):
        return lambda: get_secret(key) or ""

    NI_ANSWERS.clear()
    NI_ANSWERS.update({
        # ── step_install_dir ─────────────────────────────────────────────
        "Install directory on Mini": lambda: state["data"].get("mini_install_dir") or "~/yabby",
        # ── step_mlx_model ───────────────────────────────────────────────
        "MLX model id": lambda: state["data"].get("mlx_model_id") or DEFAULT_MLX_MODEL_ID,
        # ── step_agent_name (via prompt() wrapper after our earlier fix) ─
        "Agent name": lambda: state["data"].get("agent_name") or "Yabby",
        # ── step_domain_email ────────────────────────────────────────────
        "What domain": lambda: state["data"]["domain"],
        "Assistant email address": lambda: state["data"]["assistant_email"],
        "Your email address": lambda: state["data"]["owner_email"],
        # ── step_cloudflare_dns: password prompt for the CF token ────────
        "Cloudflare API token": from_secret("CLOUDFLARE_TOKEN"),
        # ── step_resend ──────────────────────────────────────────────────
        "Resend API key": from_secret("RESEND_API_KEY"),
        # ── step_telegram ────────────────────────────────────────────────
        "Telegram bot token": from_secret("TELEGRAM_BOT_TOKEN"),
        "Telegram numeric user ID": from_secret("TELEGRAM_USER_ID"),
        # ── step_calendars ───────────────────────────────────────────────
        "iCloud calendar URL": lambda: get_secret("ICAL_ICLOUD") or "",
        "Google Calendar iCal URL": lambda: get_secret("ICAL_GOOGLE") or "",
        "Work calendar iCal URL": lambda: get_secret("ICAL_M365") or "",
        # ── step_backup: force the "number" picker to fall through to the
        #    explicit-path branch, then provide BACKUP_DEST from the seed.
        "Use which volume": lambda: "",
        "Backup destination path on Mini": lambda: state["data"].get("backup_dest") or "",
        # ── step_blog_setup: 3-way blog title/tagline picker.
        #
        # Default: option 3 (use defaults — title=AGENT_NAME, no tagline).
        #
        # Override via the seed file's `external_optional.GHOST_BLOG_MODE`
        # field, which can be:
        #   "auto"     — pick option 2 (auto-generate via local Qwen3.5)
        #                NOTE: this only works if mlx-vlm.server is already
        #                running on 127.0.0.1:11435 by the time step_blog_setup
        #                runs. In a fresh install that's true (mlx-vlm is
        #                started in step 14, blog setup is step 20).
        #   "manual"   — pick option 1 (type them yourself). The seed can then
        #                supply GHOST_BLOG_TITLE + GHOST_BLOG_DESCRIPTION
        #                under external_optional and they'll be honoured.
        #   "default"  — pick option 3 (this is the default if the field is
        #                missing or set to None).
        #
        # If GHOST_BLOG_TITLE is already set in external_optional, manual
        # mode is the obvious match — but the operator can set GHOST_BLOG_MODE
        # explicitly if they want to override that inference.
        "Choose 1/2/3":            lambda: _seed_blog_mode_to_picker(),
        "Blog title":              from_secret("GHOST_BLOG_TITLE"),
        "Blog tagline":            from_secret("GHOST_BLOG_DESCRIPTION"),
    })

    # Confirms — match the exact substring in the wizard's labels.
    blog_enabled = bool(SEED["external_optional"].get("GHOST_URL"))
    NI_CONFIRMS.clear()
    NI_CONFIRMS.update({
        "Resume from where you left off":               False,  # ignored — --force nukes state
        "Continue anyway":                              False,
        "Skip Tailscale setup":                         True,   # tolerate missing tailscale
        "hosted on Cloudflare":                         True,
        "Use Resend for reliable outbound email":       True,
        "Open Google Calendar settings":                False,
        "Apply macOS defaults on Mini":                 True,
        "Install dotfiles on Mini":                     True,
        "Set this Mac as a Tailscale exit node":        True,
        "Use this volume for backups":                  True,
        "Apply hardened sshd config to Mini":           True,
        "Set up blog now":                              blog_enabled,
    })


def _run_non_interactive(seed_path: Path) -> None:
    """Non-interactive entry point: parse seed, seed secrets.env, run wizard."""
    global SEED, NON_INTERACTIVE

    console.print(
        Panel(
            f"[bold cyan]yabby — non-interactive setup[/bold cyan]\n\n"
            f"  Seed file     : [cyan]{seed_path}[/cyan]\n"
            f"  Dry run       : {DRY_RUN}\n"
            f"  Force fresh   : {FORCE}\n"
            f"  Gen missing   : {GENERATE_MISSING}\n",
            title="Non-interactive Mode",
            border_style="cyan",
        )
    )

    SEED = load_seed(seed_path)
    validate_seed(SEED)
    console.print("[green]Seed validated.[/green]")

    if DRY_RUN:
        console.print(
            Panel(
                "\n".join([
                    f"[bold]Would configure:[/bold]",
                    f"  Domain          : {SEED['config']['DOMAIN']}",
                    f"  Agent name      : {SEED['config']['AGENT_NAME']}",
                    f"  Owner email     : {SEED['config']['OWNER_EMAIL']}",
                    f"  Assistant email : {SEED['config']['ASSISTANT_EMAIL']}",
                    f"  MLX model       : {SEED['config'].get('MLX_MODEL_ID') or DEFAULT_MLX_MODEL_ID}",
                    f"  Backup dest     : {SEED['config'].get('BACKUP_DEST') or '(none)'}",
                    "",
                    f"[bold]External secrets (will be written to secrets.env):[/bold]",
                    *[f"  {k}: provided" for k in SEED_FIELDS_EXTERNAL_REQUIRED],
                    "",
                    f"[bold]Optional (skipped if null):[/bold]",
                    *[f"  {k}: {'set' if SEED['external_optional'].get(k) else 'skipped'}"
                      for k in SEED_FIELDS_EXTERNAL_OPTIONAL],
                    "",
                    f"[bold]Internal (will be generated if null):[/bold]",
                    *[
                        f"  {k}: "
                        + (
                            "provided"
                            if SEED['internal_generated'].get(k)
                            else ("minted by Ghost on first boot" if k == "GHOST_ADMIN_API_KEY"
                                  else "would generate")
                        )
                        for k in SEED_FIELDS_INTERNAL_GENERATED
                    ],
                ]),
                title="Dry Run Summary",
                border_style="yellow",
            )
        )
        console.print("[yellow]--dry-run: no files written, no services started.[/yellow]")
        return

    if not LOCAL_MODE and (not MINI_FQDN or not MINI_USER):
        console.print(
            "[red]YABBY_MINI_FQDN and YABBY_MINI_USER must be set "
            "before the non-interactive path can reach the Mini "
            "(or pass --local to run directly on the Mini).[/red]"
        )
        sys.exit(1)

    if not remote_ok("true"):
        target = "locally" if LOCAL_MODE else f"Mini at {MINI_FQDN}"
        console.print(f"[red]Cannot reach {target}. "
                      f"{'Check bash is on PATH.' if LOCAL_MODE else 'Check Tailscale + SSH key.'}[/red]")
        sys.exit(1)

    CONFIG_DIR.mkdir(parents=True, exist_ok=True)

    # Fresh wizard state when --force; otherwise load any existing state
    # but don't trip the resume prompt (NI_CONFIRMS covers it anyway).
    if FORCE and STATE_FILE.exists():
        STATE_FILE.unlink()
        console.print("[dim]--force: removed existing wizard-state.json[/dim]")
    state = load_state()

    # Prime state["data"] and secrets.env from the seed BEFORE priming the
    # NI lookup tables — the lookups read from both.
    seed_config_to_state(SEED, state)
    apply_seed_secrets(SEED)
    _ni_prime_answers(state)
    NON_INTERACTIVE = True
    save_state(state)

    total_steps = len(STEPS)
    try:
        for step_num, step_name, step_fn in STEPS:
            if is_complete(state, step_num) and step_num != 0:
                console.print(f"[dim]Step {step_num} ({step_name}): already complete — skipping.[/dim]")
                continue
            step_fn(state)
    except SeedError as exc:
        console.print(f"\n[red]Seed error: {exc}[/red]")
        sys.exit(1)
    except KeyboardInterrupt:
        console.print("\n[yellow]Non-interactive run interrupted. Progress saved.[/yellow]")
        sys.exit(1)
    finally:
        CONFIG_FILE.touch(exist_ok=True)

    done = len([s for s in state["completed_steps"]])
    console.print(
        f"\n[bold green]Non-interactive setup complete: "
        f"{done}/{total_steps} steps, "
        f"{len(NI_GENERATED_SECRETS)} generated secrets, "
        f"{len(NI_SKIPPED_OPTIONAL)} skipped optional fields.[/bold green]"
    )


def main() -> None:
    import argparse

    global NON_INTERACTIVE, DRY_RUN, FORCE, GENERATE_MISSING

    parser = argparse.ArgumentParser(
        description="yabby setup wizard",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        "--specialist",
        action="store_true",
        help="Run in non-interactive specialist mode (RPi5 / secondary node)",
    )
    parser.add_argument(
        "--config",
        metavar="PATH",
        help="Path to specialist config env file (required with --specialist)",
    )
    parser.add_argument(
        "--seed",
        metavar="FILE",
        help="Path to a seed JSON file. Implies --non-interactive. "
             "See docs/seed-file.md for the schema.",
    )
    parser.add_argument(
        "--non-interactive",
        action="store_true",
        help="Run without any TTY prompts. Requires --seed.",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Parse+validate the seed and print what would happen, without "
             "writing secrets.env or starting any services.",
    )
    parser.add_argument(
        "--force",
        action="store_true",
        help="Ignore any existing wizard-state.json and start fresh.",
    )
    parser.add_argument(
        "--local",
        action="store_true",
        help="Run the wizard directly on the target Mini instead of driving "
             "it over SSH. remote_run/remote_output/remote_upload all execute "
             "locally. Used for dress-rehearsal rebuilds on the Mini itself "
             "and for single-machine installs where there is no admin MacBook.",
    )
    parser.add_argument(
        "--generate-missing",
        dest="generate_missing",
        action="store_true",
        default=None,
        help="Generate fresh values for null internal_generated fields "
             "(default: on when --seed is set).",
    )
    parser.add_argument(
        "--no-generate-missing",
        dest="generate_missing",
        action="store_false",
        help="Refuse to generate missing internal secrets — fail instead.",
    )
    args = parser.parse_args()

    global LOCAL_MODE, MINI_FQDN, MINI_USER
    if args.local or MINI_FQDN.lower() in ("local", "localhost", ""):
        LOCAL_MODE = True
        # Auto-populate sentinel values so downstream code that formats
        # strings like f"{MINI_USER}@{MINI_FQDN}" still produces something
        # readable (nothing uses it for SSH in LOCAL_MODE anyway).
        if not MINI_FQDN or MINI_FQDN.lower() in ("local", "localhost"):
            MINI_FQDN = "localhost"
        if not MINI_USER:
            import getpass
            MINI_USER = getpass.getuser()

    if args.specialist:
        if not args.config:
            console.print("[red]--specialist requires --config /path/to/specialist-config.env[/red]")
            sys.exit(1)
        run_specialist(args.config)
        return

    # Non-interactive / seed path.
    if args.seed or args.non_interactive:
        if not args.seed:
            console.print("[red]--non-interactive requires --seed PATH[/red]")
            sys.exit(1)
        DRY_RUN = bool(args.dry_run)
        FORCE = bool(args.force)
        # Default on when --seed is set unless --no-generate-missing.
        GENERATE_MISSING = True if args.generate_missing is None else bool(args.generate_missing)
        try:
            _run_non_interactive(Path(args.seed).expanduser())
        except SeedError as exc:
            console.print(f"[red]Seed error: {exc}[/red]")
            sys.exit(1)
        return

    # Normal (primary) wizard — requires Mini env vars from install.sh
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)

    if not MINI_FQDN or not MINI_USER:
        console.print(
            "[red]YABBY_MINI_FQDN and YABBY_MINI_USER must be set.[/red]\n"
            "Run the wizard via install.sh (local mode is the default), or\n"
            "set --local to run directly on the target machine.\n\n"
            "For manual remote invocation:\n"
            "  export YABBY_MINI_FQDN=claw.your-tailnet.ts.net\n"
            "  export YABBY_MINI_USER=yourname\n"
            "  export YABBY_SSH_KEY=~/.ssh/yabby\n"
            "  uv run scripts/wizard.py"
        )
        sys.exit(1)

    if not remote_ok("true"):
        console.print(f"[red]Cannot reach Mini at {MINI_FQDN}.[/red]\n"
                      "Check Tailscale is connected and the SSH key is correct.")
        sys.exit(1)

    state = load_state()

    try:
        for step_num, step_name, step_fn in STEPS:
            if is_complete(state, step_num) and step_num != 0:
                console.print(f"[dim]Step {step_num} ({step_name}): already complete — skipping.[/dim]")
                continue
            step_fn(state)
    except KeyboardInterrupt:
        console.print("\n\n[yellow]Wizard interrupted. Progress saved — run again to resume.[/yellow]")
        sys.exit(1)
    except SystemExit:
        raise
    except Exception as exc:
        console.print(f"\n[red]Unexpected error in wizard: {exc}[/red]")
        console.print_exception()
        console.print("[yellow]Progress saved. Run again to resume from the last completed step.[/yellow]")
        sys.exit(1)
    finally:
        # Ensure config file exists even if optional steps were skipped.
        # Other scripts (health-check.sh, backup.sh) source this file.
        CONFIG_FILE.touch(exist_ok=True)


if __name__ == "__main__":
    main()
