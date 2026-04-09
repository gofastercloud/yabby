#!/usr/bin/env python3
"""OpenDeclawed setup wizard.

Interactive Rich TUI that guides the user through the full OpenDeclawed
setup: system checks, Ollama + model, domain/email, DNS, SMTP, Telegram,
calendars, config generation, Tailscale, image digest pinning, macOS
defaults, dotfiles, stack start, and backup.

State is persisted to ~/.opendeclawed/wizard-state.json so the wizard
can resume after interruption.
"""

from __future__ import annotations

import json
import os
import platform
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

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
CONFIG_DIR = Path.home() / ".opendeclawed"
STATE_FILE = CONFIG_DIR / "wizard-state.json"
CONFIG_FILE = CONFIG_DIR / "config"
ENV_FILE = CONFIG_DIR / ".env"
LIFE_FIREWALL_ENV = CONFIG_DIR / "life-firewall.env"
MODELFILE = PROJECT_DIR / "configs" / "Modelfile"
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
# Secrets helpers — ~/.opendeclawed/secrets.env (mode 0600)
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


def _shell_escape(value: str) -> str:
    """POSIX-safe single-quote escape for use as RHS of KEY=... in a file
    later sourced by bash. Handles single quotes, multiline, unicode, etc."""
    return "'" + value.replace("'", "'\\''") + "'"


def _unescape_single_quoted(rhs: str) -> str:
    """Reverse of _shell_escape for the `'...'` form."""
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
            "# OpenDeclawed secrets — managed by scripts/wizard.py",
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
    """Idempotently write a secret to ~/.opendeclawed/secrets.env."""
    entries = _read_secrets_file()
    entries[key] = value
    _write_secrets_file(entries)


def get_secret(key: str) -> str:
    """Read a secret from ~/.opendeclawed/secrets.env. '' if missing."""
    return _read_secrets_file().get(key, "")


def delete_secret(key: str) -> None:
    """Remove a secret from secrets.env (no-op if absent)."""
    entries = _read_secrets_file()
    if key in entries:
        entries.pop(key)
        _write_secrets_file(entries)


def secret_exists(key: str) -> bool:
    return key in _read_secrets_file()


# Compatibility shims: legacy names used in earlier wizard.py versions.
keychain_set = store_secret
keychain_get = get_secret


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
# API helpers
# ---------------------------------------------------------------------------

def verify_cloudflare_token(token: str) -> bool:
    try:
        resp = httpx.get(
            "https://api.cloudflare.com/client/v4/user/tokens/verify",
            headers={"Authorization": f"Bearer {token}"},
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

def prompt(label: str, default: str = "", password: bool = False) -> str:
    """Prompt the user, with optional default. Never echoes passwords."""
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
    return Confirm.ask(label, default=default, console=console)


def wait_for_enter(msg: str = "Press Enter to continue") -> None:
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


# ---------------------------------------------------------------------------
# Ollama helpers
# ---------------------------------------------------------------------------

MODEL_TABLE = [
    (0,  16,  "gemma4:e4b",    "4.5B dense",      "~3.5 GB"),
    (17, 24,  "gemma4:26b",    "25.8B MoE",        "~18 GB"),
    (25, 32,  "gemma4:31b",    "30.7B dense",      "~20 GB"),
    (33, 48,  "gemma4:31b",    "30.7B dense Q8",   "~24 GB"),
    (49, 64,  "qwen3.5:72b",   "72B",              "~40 GB"),
    (65, 96,  "qwen3.5:72b",   "72B",              "~40 GB"),
    (97, 128, "qwen3.5:122b",  "122B",             "~70 GB"),
    (129, 9999, "qwen3.5:235b", "235B",            "~130 GB"),
]


def detect_model(ram_gib: int) -> str:
    script = PROJECT_DIR / "scripts" / "detect-model.sh"
    if script.exists():
        result = subprocess.run(
            ["bash", str(script)],
            capture_output=True,
            text=True,
        )
        if result.returncode == 0:
            return result.stdout.strip()
    # Fallback: inline logic
    for lo, hi, tag, _, _ in MODEL_TABLE:
        if lo <= ram_gib <= hi:
            return tag
    return "gemma4:26b"


def ollama_list_models() -> list[str]:
    result = subprocess.run(["ollama", "list"], capture_output=True, text=True)
    if result.returncode != 0:
        return []
    lines = result.stdout.strip().splitlines()
    # First line is header
    return [line.split()[0] for line in lines[1:] if line.strip()]


def ollama_model_exists(tag: str) -> bool:
    models = ollama_list_models()
    return any(tag in m for m in models)


def ollama_running() -> bool:
    result = subprocess.run(
        ["curl", "-sf", "http://127.0.0.1:11434/api/version"],
        capture_output=True,
    )
    return result.returncode == 0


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
    """Append or update KEY=VALUE in ~/.opendeclawed/config."""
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
    """Append KEY=VALUE to ~/.opendeclawed/.env (creating it if needed)."""
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    lines = []
    found = False
    if ENV_FILE.exists():
        for line in ENV_FILE.read_text().splitlines():
            if line.startswith(f"{key}="):
                lines.append(f"{key}={value}")
                found = True
            else:
                lines.append(line)
    if not found:
        lines.append(f"{key}={value}")
    ENV_FILE.write_text("\n".join(lines) + "\n")


# ---------------------------------------------------------------------------
# Step functions
# ---------------------------------------------------------------------------

def step_welcome(state: dict) -> None:
    """Step 0: Welcome panel."""
    console.print(
        Panel(
            "\n".join([
                "[bold cyan]OpenDeclawed Setup Wizard[/bold cyan]",
                "",
                "This wizard will configure your local AI agent from scratch.",
                "",
                "[bold]What gets installed:[/bold]",
                "  • Ollama + your chosen LLM model (from Gemma 4 to Qwen 3.5 based on your RAM)",
                "  • 6-container Docker sidecar stack (agent, mail, DNS, search, firewall, logs)",
                "  • Tailscale mesh VPN (optional exit node)",
                "  • Restic encrypted backups to external drive",
                "  • macOS server defaults, dotfiles, launchd agents",
                "",
                "[bold]Estimated time:[/bold] ~15 minutes + model download",
                "(Model download: ~4 GB for gemma4:e4b up to ~130 GB for qwen3.5:235b)",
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
    """Step 1: System checks."""
    console.rule("[bold]Step 1: System Check[/bold]")

    ram_gib = get_ram_gib()
    chip = get_chip()
    free_disk = get_free_disk_gib()
    apple_si = is_apple_silicon()

    table = Table(title="System Summary", show_header=False, box=None)
    table.add_column("Key", style="bold")
    table.add_column("Value")
    table.add_row("Chip", chip)
    table.add_row("RAM", f"{ram_gib} GiB" + (" [yellow](< 16 GiB — model choice limited)[/yellow]" if ram_gib < 16 else ""))
    table.add_row("Free Disk", f"{free_disk} GiB" + (" [red](< 50 GiB — model may not fit)[/red]" if free_disk < 50 else ""))
    table.add_row("Architecture", platform.machine() + (" [green](Apple Silicon)[/green]" if apple_si else " [red](Intel — not supported)[/red]"))
    console.print(table)

    if ram_gib < 16:
        console.print("[yellow]Warning: < 16 GiB RAM. Only gemma4:e4b (4.5B) will fit.[/yellow]")
    if free_disk < 50:
        console.print(
            "[red]Warning: < 50 GiB free disk space. The model download may fail. "
            "Free up space before continuing.[/red]"
        )
    if not apple_si:
        console.print("[red]Error: Apple Silicon required. Intel is not supported.[/red]")
        if not confirm("Continue anyway (not recommended)?", default=False):
            sys.exit(1)

    # Check OrbStack
    console.print("\nChecking OrbStack...")
    if not run_ok(["docker", "info"]):
        console.print("[yellow]OrbStack not running — launching...[/yellow]")
        subprocess.run(["open", "-a", "OrbStack"], check=False)
        with Progress(SpinnerColumn(), TextColumn("Waiting for Docker socket..."), console=console) as progress:
            task = progress.add_task("wait", total=None)
            for _ in range(60):
                if run_ok(["docker", "info"]):
                    break
                time.sleep(1)
        if not run_ok(["docker", "info"]):
            console.print("[red]OrbStack failed to start. Please open it manually and retry.[/red]")
            sys.exit(1)
    console.print("[green]OrbStack running.[/green]")

    state["data"]["ram_gib"] = ram_gib
    state["data"]["chip"] = chip
    state["data"]["free_disk_gib"] = free_disk
    mark_complete(state, 1)


def step_install_dir(state: dict) -> None:
    """Step 2: Install directory."""
    console.rule("[bold]Step 2: Install Directory[/bold]")

    default_dir = str(PROJECT_DIR)
    saved = state["data"].get("opendeclawed_dir", read_config("OPENDECLAWED_DIR"))
    default = saved or default_dir

    install_dir = prompt("Where is (or will be) OpenDeclawed installed?", default=default)
    install_dir = str(Path(install_dir).expanduser().resolve())

    state["data"]["opendeclawed_dir"] = install_dir
    write_config("OPENDECLAWED_DIR", install_dir)
    console.print(f"[green]Install directory: {install_dir}[/green]")
    mark_complete(state, 2)


def step_ollama_model(state: dict) -> None:
    """Step 3: Ollama + model."""
    console.rule("[bold]Step 3: Ollama + Model[/bold]")

    if not shutil.which("ollama"):
        console.print("[red]Ollama not found. Install via: brew install ollama[/red]")
        sys.exit(1)
    console.print(f"[green]Ollama found: {run_output(['ollama', '--version'])}[/green]")

    ram_gib = state["data"].get("ram_gib", get_ram_gib())
    recommended = detect_model(ram_gib)

    # Print RAM-to-model table
    table = Table(title="Model Selection Guide")
    table.add_column("RAM", style="cyan")
    table.add_column("Recommended Model", style="bold")
    table.add_column("Description")
    table.add_column("VRAM")
    for lo, hi, tag, desc, vram in MODEL_TABLE:
        highlight = tag == recommended
        style = "bold green" if highlight else ""
        marker = " ◄ you" if highlight else ""
        table.add_row(
            f"{lo}–{hi} GiB",
            tag + marker,
            desc,
            vram,
            style=style,
        )
    console.print(table)

    if recommended == "gemma4:31b":
        console.print(
            "[yellow]Warning: OLLAMA_FLASH_ATTENTION=1 is UNSAFE with gemma4:31b. "
            "The wizard will disable it for this model.[/yellow]"
        )

    model_tag = prompt("Model tag to use", default=recommended)
    state["data"]["model_tag"] = model_tag

    # Check if already pulled
    existing = ollama_list_models()
    console.print(f"\nInstalled models: {', '.join(existing) if existing else 'none'}")

    if not ollama_model_exists(model_tag):
        if confirm(f"Pull {model_tag} now? (this may take a while)", default=True):
            console.print(f"\n[cyan]Pulling {model_tag}...[/cyan]")
            console.print("[dim]Progress is shown by ollama directly.[/dim]\n")
            result = subprocess.run(["ollama", "pull", model_tag])
            if result.returncode != 0:
                console.print(f"[red]Failed to pull {model_tag}. Check your internet connection.[/red]")
                sys.exit(1)
            console.print(f"[green]Model {model_tag} pulled.[/green]")
    else:
        console.print(f"[green]Model {model_tag} already present.[/green]")

    # Patch Modelfile and create the opendeclawed model
    modelfile_content = MODELFILE.read_text()
    modelfile_content = re.sub(r"^FROM .+$", f"FROM {model_tag}", modelfile_content, flags=re.MULTILINE)
    patched_modelfile = CONFIG_DIR / "Modelfile"
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    patched_modelfile.write_text(modelfile_content)

    console.print(f"\n[cyan]Creating opendeclawed model from Modelfile...[/cyan]")
    result = subprocess.run(["ollama", "create", "opendeclawed", "-f", str(patched_modelfile)])
    if result.returncode != 0:
        console.print("[red]Failed to create opendeclawed model.[/red]")
        sys.exit(1)
    console.print("[green]opendeclawed model created.[/green]")

    mark_complete(state, 3)


def step_domain_email(state: dict) -> None:
    """Step 4: Domain + email setup."""
    console.rule("[bold]Step 4: Domain & Email[/bold]")

    saved_domain = state["data"].get("domain", "")
    domain = prompt("What domain will your assistant use? (e.g. example.com)", default=saved_domain)
    domain = domain.strip().lower().lstrip("@")

    saved_assistant_email = state["data"].get("assistant_email", f"assistant@{domain}")
    assistant_email = prompt("Assistant email address", default=saved_assistant_email)

    saved_owner_email = state["data"].get("owner_email", f"me@{domain}")
    owner_email = prompt("Your email address (where the assistant sends summaries)", default=saved_owner_email)

    saved_agent_name = state["data"].get("agent_name", "Declawed")
    agent_name = prompt("Agent name", default=saved_agent_name)

    state["data"]["domain"] = domain
    state["data"]["assistant_email"] = assistant_email
    state["data"]["owner_email"] = owner_email
    state["data"]["agent_name"] = agent_name

    append_env("ASSISTANT_DOMAIN", domain)
    append_env("ASSISTANT_EMAIL", assistant_email)
    append_env("OWNER_EMAIL", owner_email)
    append_env("AGENT_NAME", agent_name)

    console.print(f"\n[green]Domain: {domain}[/green]")
    console.print(f"[green]Assistant: {assistant_email}[/green]")
    console.print(f"[green]Owner: {owner_email}[/green]")
    mark_complete(state, 4)


def step_cloudflare_dns(state: dict) -> None:
    """Step 5: Cloudflare DNS or manual."""
    console.rule("[bold]Step 5: DNS Setup[/bold]")

    domain = state["data"]["domain"]
    assistant_email = state["data"]["assistant_email"]

    use_cf = confirm(f"Is {domain} hosted on Cloudflare?", default=True)
    state["data"]["cloudflare_enabled"] = use_cf

    if use_cf:
        console.print(
            Panel(
                "\n".join([
                    "1. Open the Cloudflare API tokens page (browser will open)",
                    "2. Click [bold]Create Token[/bold]",
                    "3. Use the [bold]Edit zone DNS[/bold] template",
                    f"4. Scope the token to zone: [bold]{domain}[/bold]",
                    "5. Click [bold]Continue to summary[/bold] → [bold]Create Token[/bold]",
                    "6. Copy the token and paste it below",
                ]),
                title="Cloudflare API Token",
                border_style="yellow",
            )
        )
        open_browser("https://dash.cloudflare.com/profile/api-tokens")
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

        # Add essential DNS records
        records_to_add = [
            # (type, name, content, priority)
            ("MX", domain, f"mail.{domain}", 10),
            ("A", f"mail.{domain}", "YOUR_SERVER_IP", None),
            ("TXT", domain, f"v=spf1 include:_spf.resend.com ~all", None),
            ("TXT", f"_dmarc.{domain}", f"v=DMARC1; p=quarantine; rua=mailto:dmarc@{domain}", None),
        ]

        console.print("\n[cyan]Adding base DNS records...[/cyan]")
        console.print("[yellow]Note: You will need to update the A record for mail.{} with your server's public IP.[/yellow]".format(domain))
        for rtype, name, content, prio in records_to_add:
            if "YOUR_SERVER_IP" in content:
                console.print(f"[dim]  Skipping A record — update manually with your public IP[/dim]")
                continue
            ok_flag = add_cloudflare_dns_record(cf_token, zone_id, rtype, name, content, priority=prio)
            status = "[green]✓[/green]" if ok_flag else "[yellow]already exists or skipped[/yellow]"
            console.print(f"  {status} {rtype} {name} → {content}")

    else:
        # Manual DNS instructions
        table = Table(title=f"Required DNS Records for {domain}")
        table.add_column("Type", style="bold")
        table.add_column("Name")
        table.add_column("Value")
        table.add_column("Notes")
        table.add_row("MX",  domain,            f"10 mail.{domain}", "Priority 10")
        table.add_row("A",   f"mail.{domain}",  "<your server IP>",  "Public IP of this Mac")
        table.add_row("TXT", domain,            "v=spf1 include:_spf.resend.com ~all", "SPF (if using Resend)")
        table.add_row("TXT", f"_dmarc.{domain}", f"v=DMARC1; p=quarantine; rua=mailto:dmarc@{domain}", "DMARC")
        console.print(table)
        console.print("\nAdd these records to your DNS provider, then press Enter to continue.")
        wait_for_enter()

        # Verify MX propagation
        console.print(f"Checking MX propagation for {domain}...")
        mx_records = check_mx_propagation(domain)
        if mx_records:
            console.print(f"[green]MX records found: {', '.join(mx_records)}[/green]")
        else:
            console.print("[yellow]No MX records found yet — DNS propagation can take up to 48h.[/yellow]")
            console.print("[yellow]You can continue — just ensure MX is set before the stack receives mail.[/yellow]")

    mark_complete(state, 5)


def step_resend(state: dict) -> None:
    """Step 6: Resend SMTP relay."""
    console.rule("[bold]Step 6: Outbound Email (Resend)[/bold]")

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

    # If Cloudflare is configured, offer to add Resend's DNS records automatically
    if state["data"].get("cloudflare_enabled") and state["data"].get("cloudflare_zone_id"):
        cf_token = get_secret("CLOUDFLARE_TOKEN")
        zone_id = state["data"]["cloudflare_zone_id"]
        console.print("\n[cyan]Fetching Resend DNS records...[/cyan]")
        try:
            resp = httpx.get(
                "https://api.resend.com/domains",
                headers={"Authorization": f"Bearer {resend_key}"},
                timeout=10,
            )
            domains_data = resp.json()
            matching = [d for d in domains_data.get("data", []) if d.get("name") == domain]
            if matching:
                dns_records = matching[0].get("dnsProvider", {}).get("records", [])
                if dns_records:
                    console.print(f"[cyan]Adding {len(dns_records)} Resend DNS records via Cloudflare...[/cyan]")
                    for rec in dns_records:
                        ok_flag = add_cloudflare_dns_record(
                            cf_token, zone_id,
                            rec.get("type", "TXT"),
                            rec.get("name", ""),
                            rec.get("value", rec.get("content", "")),
                        )
                        status = "[green]✓[/green]" if ok_flag else "[yellow]skipped[/yellow]"
                        console.print(f"  {status} {rec.get('type')} {rec.get('name')}")
                else:
                    console.print("[dim]No DNS records returned from Resend API — add them manually.[/dim]")
            else:
                console.print(f"[yellow]Domain {domain} not yet in Resend — add it in the dashboard and run wizard again if needed.[/yellow]")
        except Exception as exc:
            console.print(f"[yellow]Could not auto-add Resend DNS records: {exc}[/yellow]")
            console.print("[yellow]Add them manually from the Resend dashboard.[/yellow]")
    else:
        console.print(
            "\n[yellow]Add the DNS records shown in your Resend dashboard to your DNS provider.[/yellow]"
        )

    mark_complete(state, 6)


def step_telegram(state: dict) -> None:
    """Step 7: Telegram bot setup."""
    console.rule("[bold]Step 7: Telegram[/bold]")

    console.print(
        Panel(
            "\n".join([
                "1. Open Telegram → [bold]@BotFather[/bold] (browser will open)",
                "2. Send: [bold]/newbot[/bold]",
                "3. Choose a display name (e.g. 'Declawed') and a username (e.g. declawed_bot)",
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
    state["data"]["telegram_user_id_set"] = True
    mark_complete(state, 7)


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
        calendars["ICAL_ICLOUD_URL"] = icloud_url.strip()

    # Google
    console.print(
        "\n[bold]Google Calendar[/bold]\n"
        "  calendar.google.com → Settings (⚙) → your calendar → 'Secret address in iCal format'"
    )
    if confirm("Open Google Calendar settings in browser?", default=False):
        open_browser("https://calendar.google.com/calendar/r/settings")
    google_url = prompt("Google Calendar iCal URL (or Enter to skip)", default="")
    if google_url.strip():
        calendars["ICAL_GOOGLE_URL"] = google_url.strip()

    # Work / other
    console.print(
        "\n[bold]Work / Other Calendar[/bold]\n"
        "  Microsoft 365: Outlook Web → Calendar → Share → Get a link → ICS format\n"
        "  Any other CalDAV/iCal provider: paste the .ics URL"
    )
    work_url = prompt("Work calendar iCal URL (or Enter to skip)", default="")
    if work_url.strip():
        calendars["ICAL_WORK_URL"] = work_url.strip()

    for key, value in calendars.items():
        store_secret(key, value)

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
    agent_name = state["data"].get("agent_name", "Declawed")
    model_tag = state["data"].get("model_tag", "gemma4:26b")
    install_dir = state["data"].get("opendeclawed_dir", str(PROJECT_DIR))

    # Generate SearXNG secret
    searxng_secret = run_output(["openssl", "rand", "-hex", "32"])
    store_secret("SEARXNG_SECRET", searxng_secret)

    # Gateway token
    gateway_token = run_output(["openssl", "rand", "-hex", "32"])
    store_secret("OPENCLAW_GATEWAY_TOKEN", gateway_token)

    # Persist env vars
    append_env("SEARXNG_SECRET", searxng_secret)
    append_env("OPENDECLAWED_DIR", install_dir)
    append_env("TZ", run_output(["readlink", "/etc/localtime"]).split("zoneinfo/")[-1] if Path("/etc/localtime").exists() else "UTC")

    # Patch openclaw.json with domain / email variables
    if OPENCLAW_JSON.exists():
        content = OPENCLAW_JSON.read_text()
        content = substitute_template(content, {
            "DOMAIN": domain,
            "ASSISTANT_EMAIL": assistant_email,
            "OWNER_EMAIL": owner_email,
            "AGENT_NAME": agent_name,
        })
        out_path = CONFIG_DIR / "openclaw.json"
        out_path.write_text(content)
        console.print(f"[green]openclaw.json written to {out_path}[/green]")

    # Patch Modelfile with model tag (already done in step 3 but re-apply here for completeness)
    if MODELFILE.exists():
        content = MODELFILE.read_text()
        content = re.sub(r"^FROM .+$", f"FROM {model_tag}", content, flags=re.MULTILINE)
        out_path = CONFIG_DIR / "Modelfile"
        out_path.write_text(content)
        console.print(f"[green]Modelfile written to {out_path}[/green]")

    write_config("OPENDECLAWED_DIR", install_dir)
    write_config("TAILSCALE_EXIT_NODE", "false")

    console.print("[green]Configs generated.[/green]")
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
        "Exit node clients (MacBook, iPhone, iPad) route their internet traffic\n"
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
        subprocess.run(
            ["tailscale", "set", "--advertise-exit-node"],
            check=False,
        )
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
        subprocess.run(["tailscale", "set", "--advertise-exit-node=false"], check=False)
        write_config("TAILSCALE_EXIT_NODE", "false")

    # Tailscale serve for Dozzle
    console.print("\n[cyan]Configuring Tailscale serve for Dozzle (log viewer)...[/cyan]")
    result = subprocess.run(
        ["tailscale", "serve", "--bg", "http://127.0.0.1:9999"],
        capture_output=True,
    )
    if result.returncode == 0:
        ts_hostname = tailscale_hostname()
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

    if not run_ok(["docker", "info"]):
        console.print("[yellow]Docker not running — skipping image pinning.[/yellow]")
        mark_complete(state, 12)
        return

    # Extract image references from docker-compose.yml (skip 'build:' services)
    compose_content = DOCKER_COMPOSE.read_text()
    image_pattern = re.compile(r"^\s+image:\s+(.+?)(?:@sha256:[0-9a-f]+)?\s*$", re.MULTILINE)
    image_refs = [m.group(1).strip() for m in image_pattern.finditer(compose_content)]
    # Filter out placeholder digests (abc123...) or images with build context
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
            progress.update(task, description=f"Pinning {image.split('/')[-1].split('@')[0][:30]}")
            digest = get_image_digest(image)
            if digest:
                pin_docker_compose_image(DOCKER_COMPOSE, image, digest)
                console.print(f"  [green]✓[/green] {image.split('/')[-1]}: {digest[:20]}...")
            else:
                console.print(f"  [yellow]✗[/yellow] Could not pin {image} — skipping")
            progress.advance(task)

    console.print(f"[green]docker-compose.yml updated with pinned digests.[/green]")
    mark_complete(state, 12)


def step_macos_defaults(state: dict) -> None:
    """Step 13: macOS defaults."""
    console.rule("[bold]Step 13: macOS Server Defaults[/bold]")

    defaults_script = PROJECT_DIR / "macos" / "defaults.sh"
    if not defaults_script.exists():
        console.print("[yellow]macos/defaults.sh not found — skipping.[/yellow]")
        mark_complete(state, 13)
        return

    console.print(
        "This will apply macOS server defaults:\n"
        "  • Disable sleep and screensaver\n"
        "  • Enable SSH, Remote Login\n"
        "  • Set automatic login\n"
        "  • Configure hostname and timezone\n\n"
        "[dim]sudo is required. Review macos/defaults.sh before proceeding.[/dim]"
    )

    if not confirm("Apply macOS server defaults?", default=True):
        console.print("[dim]Skipped — you can run macos/defaults.sh manually later.[/dim]")
        mark_complete(state, 13)
        return

    result = subprocess.run(["bash", str(defaults_script)])
    if result.returncode == 0:
        console.print("[green]macOS defaults applied.[/green]")
    else:
        console.print("[yellow]defaults.sh exited with errors — check output above.[/yellow]")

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

    available = {k: v for k, v in DOTFILE_MAP.items() if (dotfiles_dir / k).exists()}
    if not available:
        console.print("[dim]No dotfiles found to install.[/dim]")
        mark_complete(state, 14)
        return

    console.print("Available dotfiles:")
    for src_name, dest in available.items():
        exists = "[yellow](exists — will back up)[/yellow]" if dest.exists() else "[dim](new)[/dim]"
        console.print(f"  {src_name} → {dest}  {exists}")

    if not confirm("\nInstall OpenDeclawed dotfiles?", default=True):
        console.print("[dim]Skipped.[/dim]")
        mark_complete(state, 14)
        return

    for src_name, dest in available.items():
        src = dotfiles_dir / src_name
        # Back up existing
        if dest.exists() or dest.is_symlink():
            bak = Path(str(dest) + ".bak")
            dest.rename(bak)
            console.print(f"  [dim]Backed up {dest.name} → {bak.name}[/dim]")
        # Create parent dirs if needed
        dest.parent.mkdir(parents=True, exist_ok=True)
        # Symlink
        dest.symlink_to(src)
        console.print(f"  [green]✓[/green] {src_name} → {dest}")

    mark_complete(state, 14)


def step_start_stack(state: dict) -> None:
    """Step 15: Start the stack."""
    console.rule("[bold]Step 15: Start the Stack[/bold]")

    install_dir = state["data"].get("opendeclawed_dir", str(PROJECT_DIR))
    scripts_dir = Path(install_dir) / "scripts"

    # Install launchd agents
    install_launchd = scripts_dir / "install-launchd.sh"
    if install_launchd.exists():
        console.print("[cyan]Installing launchd agents...[/cyan]")
        result = subprocess.run(["bash", str(install_launchd)])
        if result.returncode != 0:
            console.print("[yellow]launchd install returned non-zero — check output above.[/yellow]")
        else:
            console.print("[green]launchd agents installed.[/green]")
    else:
        console.print("[yellow]install-launchd.sh not found — skipping.[/yellow]")

    # Start the stack
    start_script = scripts_dir / "start.sh"
    if start_script.exists():
        console.print("\n[cyan]Starting OpenDeclawed stack...[/cyan]")
        console.print("[dim]This may take a minute as containers pull/start.[/dim]\n")
        result = subprocess.run(["bash", str(start_script)])
        if result.returncode != 0:
            console.print("[yellow]start.sh exited with errors — check output above.[/yellow]")
    else:
        console.print("[yellow]start.sh not found — skipping stack start.[/yellow]")

    # Run health check
    health_script = scripts_dir / "health-check.sh"
    if health_script.exists():
        console.print("\n[cyan]Running health check...[/cyan]\n")
        result = subprocess.run(["bash", str(health_script)])
        if result.returncode == 0:
            console.print("\n[green]Health check passed.[/green]")
        else:
            console.print("\n[yellow]Some health checks failed — see above. You may need to wait a minute and re-run.[/yellow]")

    mark_complete(state, 15)


def step_backup(state: dict) -> None:
    """Step 16: Restic backup setup."""
    console.rule("[bold]Step 16: Backup Setup[/bold]")

    install_dir = state["data"].get("opendeclawed_dir", str(PROJECT_DIR))

    # Detect external volumes
    external_vols = detect_external_volumes()
    backup_dest: str | None = None

    if external_vols:
        console.print("External volumes detected:")
        for i, vol in enumerate(external_vols):
            try:
                usage = shutil.disk_usage(vol)
                free_gib = usage.free // 1073741824
                total_gib = usage.total // 1073741824
                console.print(f"  [{i}] {vol} — {free_gib} GiB free / {total_gib} GiB total")
            except Exception:
                console.print(f"  [{i}] {vol}")

        vol_choice = prompt("Use which volume for backups? (number, or Enter to skip)", default="")
        if vol_choice.isdigit() and int(vol_choice) < len(external_vols):
            chosen_vol = external_vols[int(vol_choice)]
            backup_dest = str(chosen_vol / "backups" / "opendeclawed")
            state["data"]["backup_dest"] = backup_dest
            write_config("BACKUP_DEST", backup_dest)
            console.print(f"[green]Backup destination: {backup_dest}[/green]")
        else:
            console.print("[dim]Skipping external volume backup.[/dim]")
    else:
        console.print("[dim]No external volumes detected.[/dim]")
        custom_dest = prompt(
            "Backup destination path (or Enter to skip)",
            default=str(Path.home() / "opendeclawed-backup"),
        )
        if custom_dest.strip() and custom_dest != str(Path.home() / "opendeclawed-backup"):
            backup_dest = custom_dest.strip()
        elif confirm("Use default backup path?", default=True):
            backup_dest = str(Path.home() / "opendeclawed-backup")

        if backup_dest:
            state["data"]["backup_dest"] = backup_dest
            write_config("BACKUP_DEST", backup_dest)

    if not backup_dest:
        console.print("[dim]Backup setup skipped — configure BACKUP_DEST in ~/.opendeclawed/config later.[/dim]")
        mark_complete(state, 16)
        return

    if not shutil.which("restic"):
        console.print("[yellow]restic not found. Install: brew install restic[/yellow]")
        mark_complete(state, 16)
        return

    # Generate and store restic password
    existing_restic_pw = get_secret("RESTIC_PASSWORD")
    if existing_restic_pw:
        console.print("[dim]restic password already in Keychain — reusing.[/dim]")
        restic_password = existing_restic_pw
    else:
        restic_password = run_output(["openssl", "rand", "-hex", "32"])
        store_secret("RESTIC_PASSWORD", restic_password)
        console.print("[green]Restic password stored in Keychain.[/green]")

    # Init repo
    Path(backup_dest).mkdir(parents=True, exist_ok=True)
    env = os.environ.copy()
    env["RESTIC_PASSWORD"] = restic_password
    env["RESTIC_REPOSITORY"] = backup_dest

    init_result = subprocess.run(
        ["restic", "init"],
        env=env,
        capture_output=True,
        text=True,
    )
    if init_result.returncode == 0:
        console.print("[green]Restic repository initialised.[/green]")
    elif "already exists" in (init_result.stdout + init_result.stderr).lower():
        console.print("[dim]Restic repository already exists — reusing.[/dim]")
    else:
        console.print(f"[yellow]restic init: {init_result.stderr.strip()}[/yellow]")

    # Run first backup
    backup_script = Path(install_dir) / "scripts" / "backup.sh"
    if backup_script.exists():
        console.print("[cyan]Running first backup...[/cyan]")
        result = subprocess.run(
            ["bash", str(backup_script)],
            env={**os.environ, "BACKUP_DEST": backup_dest},
        )
        if result.returncode == 0:
            console.print("[green]First backup complete.[/green]")
        else:
            console.print("[yellow]Backup returned non-zero — check output above.[/yellow]")

    state["data"]["backup_configured"] = True
    mark_complete(state, 16)


def step_harden_ssh(state: dict) -> None:
    """Step 17: Harden SSH — disable password auth, require key-based login."""
    console.rule("[bold]Step 17: SSH Hardening[/bold]")

    BOOTSTRAP_CONF = Path("/etc/ssh/sshd_config.d/100-opendeclawed-bootstrap.conf")
    HARDENED_CONF  = Path("/etc/ssh/sshd_config.d/200-opendeclawed-hardened.conf")
    current_user   = os.environ.get("USER", subprocess.check_output(["id", "-un"]).decode().strip())

    if not BOOTSTRAP_CONF.exists() and not HARDENED_CONF.exists():
        console.print(
            "[dim]Bootstrap SSH config not found — skipping (SSH was not set up via bootstrap.sh).[/dim]"
        )
        _print_ssh_client_config(current_user)
        mark_complete(state, 17)
        return

    if HARDENED_CONF.exists():
        console.print("[dim]SSH already hardened — skipping.[/dim]")
        _print_ssh_client_config(current_user)
        mark_complete(state, 17)
        return

    lan_ip = local_ip() or "<mac-mini-lan-ip>"

    # ── Step A: create a dedicated SSH key on the MacBook ────────────────────
    console.print(Panel(
        "[bold]Open a new terminal on your MacBook[/bold] and run:\n\n"
        "[cyan]ssh-keygen -t ed25519 -a 100 \\\n"
        f'    -C "opendeclawed@$(hostname)" \\\n'
        "    -f ~/.ssh/opendeclawed[/cyan]\n\n"
        "When prompted for a passphrase, [bold]choose a strong one[/bold] — this key\n"
        "will be the only way in once password auth is disabled.\n\n"
        "Key details:\n"
        "  [dim]-t ed25519[/dim]   Ed25519 — compact, fast, PQC-hybrid compatible\n"
        "  [dim]-a 100[/dim]       100 KDF rounds (vs default 16) — hardens passphrase against brute-force\n"
        "  [dim]-f ~/.ssh/opendeclawed[/dim]   Dedicated key, not mixed with id_ed25519\n\n"
        "The SSH session will negotiate [bold]ML-KEM-768 + X25519[/bold] (NIST PQC hybrid)\n"
        "for key exchange — quantum-resistant even if the classical part is broken.",
        title="1 of 3 — Create SSH Key (MacBook)",
        border_style="yellow",
    ))
    input("Press Enter once the key is created (you should see ~/.ssh/opendeclawed.pub): ")

    # ── Step B: copy the public key to the Mini ───────────────────────────────
    console.print(Panel(
        "[bold]Still in the MacBook terminal:[/bold]\n\n"
        "[cyan]ssh-copy-id -i ~/.ssh/opendeclawed.pub "
        f"{current_user}@{lan_ip}[/cyan]\n\n"
        "Enter your Mac Mini password when prompted.\n"
        "This appends your public key to ~/.ssh/authorized_keys on this machine.",
        title="2 of 3 — Authorise Key (MacBook → Mini)",
        border_style="yellow",
    ))

    auth_keys = Path.home() / ".ssh" / "authorized_keys"
    input("Press Enter once ssh-copy-id has run: ")
    if not (auth_keys.exists() and auth_keys.stat().st_size > 0):
        console.print("[yellow]No authorized_keys found yet — check that ssh-copy-id succeeded.[/yellow]")
        console.print(f"Expected: {auth_keys}")
        ans2 = Prompt.ask("Continue anyway?", choices=["y", "n"], default="n")
        if ans2.lower() != "y":
            console.print("[yellow]SSH hardening skipped. Re-run the wizard to retry.[/yellow]")
            _print_ssh_client_config(current_user)
            mark_complete(state, 17)
            return

    console.print("[green]authorized_keys present.[/green]")

    # ── Step C: harden sshd ───────────────────────────────────────────────────
    console.print(Panel(
        "Disabling password auth and applying crypto hardening to sshd.\n\n"
        "KEX preference:\n"
        "  [dim]mlkem768x25519-sha256[/dim]            NIST ML-KEM-768 hybrid (preferred)\n"
        "  [dim]sntrup761x25519-sha512@openssh.com[/dim]  NTRU Prime hybrid (fallback)\n"
        "  [dim]curve25519-sha256[/dim]                 X25519 classical (last resort)\n\n"
        "Authentication: ed25519 only. ECDSA, RSA, and DSA host key types disabled.",
        title="3 of 3 — Harden sshd (this machine)",
        border_style="yellow",
    ))

    ans = Prompt.ask("Apply hardened sshd config?", choices=["y", "n"], default="y")
    if ans.lower() != "y":
        console.print("[yellow]Skipped. Remember to harden SSH manually before exposing to the internet.[/yellow]")
        _print_ssh_client_config(current_user)
        mark_complete(state, 17)
        return

    hardened_content = (
        "# OpenDeclawed — hardened sshd config\n"
        "# Replaces 100-opendeclawed-bootstrap.conf (temporary password auth)\n"
        "#\n"
        "# Auth\n"
        "PasswordAuthentication no\n"
        "KbdInteractiveAuthentication no\n"
        "PermitRootLogin no\n"
        f"AllowUsers {current_user}\n"
        "PubkeyAuthentication yes\n"
        "PubkeyAcceptedAlgorithms ssh-ed25519,sk-ssh-ed25519@openssh.com\n"
        "#\n"
        "# Key exchange — prefer NIST ML-KEM-768 hybrid, fall back to NTRU Prime hybrid\n"
        "KexAlgorithms mlkem768x25519-sha256,sntrup761x25519-sha512@openssh.com,curve25519-sha256,curve25519-sha256@libssh.org\n"
        "#\n"
        "# Ciphers and MACs — AEAD only, ETM MACs only\n"
        "Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com\n"
        "MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,umac-128-etm@openssh.com\n"
        "#\n"
        "# Host key types advertised — ed25519 only\n"
        "HostKeyAlgorithms ssh-ed25519\n"
    )

    with console.status("Writing hardened sshd config..."):
        try:
            result = subprocess.run(
                ["sudo", "tee", str(HARDENED_CONF)],
                input=hardened_content.encode(),
                capture_output=True,
                check=True,
            )
            subprocess.run(["sudo", "chmod", "644", str(HARDENED_CONF)], check=True)

            # Remove the bootstrap config
            if BOOTSTRAP_CONF.exists():
                subprocess.run(["sudo", "rm", "-f", str(BOOTSTRAP_CONF)], check=True)

            # Reload sshd
            subprocess.run(
                ["sudo", "launchctl", "kickstart", "-k", "system/com.openssh.sshd"],
                capture_output=True,
            )
        except subprocess.CalledProcessError as exc:
            console.print(f"[red]Failed to write hardened sshd config: {exc}[/red]")
            console.print("[yellow]SSH hardening skipped — do it manually.[/yellow]")
            mark_complete(state, 17)
            return

    console.print("[green]SSH hardened — password auth disabled, key-only required.[/green]")
    console.print("[dim]Verify your key works before closing this session.[/dim]")

    _print_ssh_client_config(current_user)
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
        f"    IdentityFile ~/.ssh/opendeclawed\n"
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
        f"    IdentityFile ~/.ssh/opendeclawed\n"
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


def step_done(state: dict) -> None:
    """Step 18: Final summary."""
    console.rule("[bold]Step 18: Setup Complete[/bold]")

    domain = state["data"].get("domain", "your-domain.com")
    bot_username = state["data"].get("telegram_bot_username", "your_bot")
    dozzle_ts = state["data"].get("dozzle_ts_url", "")
    exit_node = state["data"].get("tailscale_exit_node", False)
    ts_hostname = tailscale_hostname() or "your-tailscale-hostname"

    lines = [
        "[bold green]OpenDeclawed is running![/bold green]",
        "",
        "[bold]Access:[/bold]",
        f"  Dozzle (local):    http://127.0.0.1:9999",
    ]
    if dozzle_ts:
        lines.append(f"  Dozzle (Tailscale): {dozzle_ts}")
    elif exit_node:
        lines.append(f"  Dozzle (Tailscale): https://{ts_hostname}:9999")
    lines += [
        f"  Agent chat:        Telegram @{bot_username}",
        f"  Ollama API:        http://127.0.0.1:11434",
        f"  SearXNG:           http://127.0.0.1:8888",
        "",
        "[bold]Useful commands:[/bold]",
        "  od-health    →  scripts/health-check.sh",
        "  od-logs      →  http://127.0.0.1:9999",
        "  od-backup    →  scripts/backup.sh",
        "",
        "[bold]Next steps:[/bold]",
        f"  • Set up email forwarding to {state['data'].get('assistant_email', 'assistant@' + domain)} if not done",
        "  • Install Tailscale on your MacBook, iPhone, and iPad",
    ]
    if exit_node:
        lines += [
            "  • On each device: Settings → Use exit node → this Mac",
            "  • Approve exit node at: https://login.tailscale.com/admin/machines",
        ]
    lines += [
        "  • Specialist nodes: see docs/specialist-nodes.md",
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
    (3,  "Ollama + Model",           step_ollama_model),
    (4,  "Domain & Email",           step_domain_email),
    (5,  "DNS Setup",                step_cloudflare_dns),
    (6,  "Resend SMTP",              step_resend),
    (7,  "Telegram",                 step_telegram),
    (8,  "Calendars",                step_calendars),
    (9,  "Email Forwarding",         step_email_forwarding),
    (10, "Generate Configs",         step_generate_configs),
    (11, "Tailscale",                step_tailscale),
    (12, "Pin Docker Images",        step_pin_images),
    (13, "macOS Defaults",           step_macos_defaults),
    (14, "Dotfiles",                 step_dotfiles),
    (15, "Start Stack",              step_start_stack),
    (16, "Backup Setup",             step_backup),
    (17, "SSH Hardening",            step_harden_ssh),
    (18, "Done",                     step_done),
]


def main() -> None:
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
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


if __name__ == "__main__":
    main()
