#!/usr/bin/env python3
"""OpenDeclawed Setup Wizard — interactive TUI for first-time configuration.

Walks through prerequisites, secret collection, and deployment with
inline help powered by the local Gemma 4 model via Ollama.
"""

import json
import os
import re
import shutil
import subprocess
import sys
import textwrap
import time
from pathlib import Path
from urllib.error import URLError
from urllib.request import Request, urlopen

from rich.console import Console
from rich.markdown import Markdown
from rich.panel import Panel
from rich.prompt import Confirm, Prompt
from rich.table import Table
from rich.text import Text

console = Console()
OLLAMA_URL = "http://localhost:11434"
OLLAMA_MODEL = "opendeclawed"
PROJECT_DIR = Path(__file__).resolve().parent.parent
CONFIG_DIR = Path.home() / ".openclaw"
LF_ENV = CONFIG_DIR / "life-firewall.env"
ODC_ENV = CONFIG_DIR / ".env"


def banner():
    console.print()
    console.print(
        Panel(
            "[bold cyan]OpenDeclawed Setup Wizard[/]\n"
            "[dim]Local AI agent · Hardened · Zero cloud[/]",
            border_style="cyan",
            padding=(1, 4),
        )
    )
    console.print()


def ask_gemma(question: str) -> str:
    """Ask the local Gemma 4 model a question via Ollama."""
    try:
        body = json.dumps({
            "model": OLLAMA_MODEL,
            "messages": [
                {"role": "system", "content": "You are a helpful setup assistant for OpenDeclawed, a local AI agent deployment. Be concise. Answer in 2-3 sentences max."},
                {"role": "user", "content": question},
            ],
            "max_tokens": 200,
        }).encode()
        req = Request(
            f"{OLLAMA_URL}/v1/chat/completions",
            data=body,
            headers={"Content-Type": "application/json"},
        )
        with urlopen(req, timeout=30) as resp:
            data = json.loads(resp.read())
            msg = data.get("choices", [{}])[0].get("message", {})
            return msg.get("reasoning") or msg.get("content") or "No response."
    except Exception:
        return "[dim](Ollama not available — skipping AI help)[/dim]"


def help_prompt(topic: str):
    """Offer AI-powered help on a topic."""
    if Confirm.ask(f"  [dim]Need help with {topic}?[/]", default=False):
        console.print()
        with console.status("[cyan]Asking Gemma 4...[/]"):
            answer = ask_gemma(f"How do I {topic}? Give step-by-step instructions.")
        # Clean up reasoning traces
        answer = re.sub(r"\*.*?\n", "", answer)
        answer = answer.strip()
        if answer:
            console.print(Panel(answer, title="[cyan]Gemma says[/]", border_style="dim"))
        console.print()


def check_mark(ok: bool) -> str:
    return "[green]OK[/]" if ok else "[red]MISSING[/]"


def step_prerequisites():
    console.rule("[bold]Step 1: Prerequisites")
    console.print()

    checks = []

    # Ollama
    ollama_ok = shutil.which("ollama") is not None
    checks.append(("Ollama", ollama_ok, "brew install ollama"))

    # Ollama running
    ollama_running = False
    try:
        urlopen(f"{OLLAMA_URL}/", timeout=3)
        ollama_running = True
    except Exception:
        pass
    checks.append(("Ollama server", ollama_running, "ollama serve (or scripts/start.sh)"))

    # Model
    model_ok = False
    if ollama_running:
        try:
            with urlopen(f"{OLLAMA_URL}/api/tags", timeout=5) as resp:
                tags = json.loads(resp.read())
                model_ok = any(m.get("name", "").startswith(OLLAMA_MODEL) for m in tags.get("models", []))
        except Exception:
            pass
    checks.append(("Gemma 4 model", model_ok, f"ollama pull gemma4:26b && ollama create {OLLAMA_MODEL} -f configs/Modelfile"))

    # Docker
    docker_ok = shutil.which("docker") is not None
    checks.append(("Docker/OrbStack", docker_ok, "Install OrbStack from orbstack.dev"))

    # Docker running
    docker_running = False
    if docker_ok:
        try:
            r = subprocess.run(["docker", "info"], capture_output=True, timeout=5)
            docker_running = r.returncode == 0
        except Exception:
            pass
    checks.append(("Docker daemon", docker_running, "Open OrbStack app"))

    # Python/uv
    uv_ok = shutil.which("uv") is not None
    checks.append(("uv (Python)", uv_ok, "brew install uv"))

    # grype
    grype_ok = shutil.which("grype") is not None
    checks.append(("Grype scanner", grype_ok, "brew install grype (optional)"))

    table = Table(title="Prerequisites", show_header=True)
    table.add_column("Component", style="bold")
    table.add_column("Status")
    table.add_column("Fix", style="dim")

    all_ok = True
    for name, ok, fix in checks:
        table.add_row(name, check_mark(ok), "" if ok else fix)
        if not ok and name not in ("Grype scanner",):
            all_ok = False

    console.print(table)
    console.print()

    if not all_ok:
        console.print("[yellow]Some prerequisites are missing. Fix them before continuing.[/]")
        if not Confirm.ask("Continue anyway?", default=False):
            raise SystemExit(1)

    return ollama_running


def step_secrets():
    console.rule("[bold]Step 2: OpenClaw Secrets")
    console.print()
    console.print("These credentials are for the [bold]OpenClaw gateway[/] (messaging channels).")
    console.print(f"Stored in: [cyan]{ODC_ENV}[/] (mode 600)")
    console.print()

    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    os.chmod(CONFIG_DIR, 0o700)

    secrets = {}

    # Slack
    console.print("[bold]Slack Bot Token[/]")
    console.print("  Create at: [link=https://api.slack.com/apps]api.slack.com/apps[/link]")
    console.print("  → Create New App → Bot → OAuth & Permissions → Bot User OAuth Token")
    help_prompt("create a Slack bot token for OpenClaw")
    val = Prompt.ask("  Slack bot token (xoxb-...)", default="")
    if val and not val.startswith("xoxb-"):
        console.print("  [yellow]Warning: Expected format xoxb-...[/]")
    secrets["SLACK_BOT_TOKEN"] = val

    # Telegram
    console.print()
    console.print("[bold]Telegram Bot Token[/]")
    console.print("  Create via: [link=https://t.me/BotFather]@BotFather[/link] on Telegram")
    console.print("  → /newbot → choose name → copy token")
    help_prompt("create a Telegram bot via BotFather")
    val = Prompt.ask("  Telegram bot token (digits:alpha)", default="")
    secrets["TELEGRAM_BOT_TOKEN"] = val

    # Owner info
    console.print()
    console.print("[bold]Owner Contact[/]")
    val = Prompt.ask("  Owner email", default="")
    secrets["OWNER_EMAIL"] = val
    val = Prompt.ask("  Owner mobile (E.164, e.g. +61400000000)", default="")
    secrets["OWNER_MOBILE"] = val

    # Gateway token
    import secrets as sec_mod
    gateway_token = sec_mod.token_hex(32)
    secrets["OPENCLAW_GATEWAY_TOKEN"] = gateway_token
    console.print(f"  [dim]Generated gateway token: {gateway_token[:8]}...[/]")

    # Slack webhook (optional)
    console.print()
    console.print("[bold]Slack Webhook (optional)[/] — for health check alerts")
    val = Prompt.ask("  Slack webhook URL", default="")
    secrets["SLACK_WEBHOOK_URL"] = val

    # Write .env (escape $ for Docker Compose env_file format)
    with open(ODC_ENV, "w") as f:
        for k, v in secrets.items():
            escaped = v.replace("\\", "\\\\").replace("$", "$$")
            f.write(f"{k}={escaped}\n")
    os.chmod(ODC_ENV, 0o600)
    console.print()
    console.print(f"[green]Secrets written to {ODC_ENV}[/]")


def step_life_firewall():
    console.rule("[bold]Step 3: Life-Firewall (Email & Calendar)")
    console.print()
    console.print("The life-firewall syncs your email and calendar into a local server.")
    console.print("OpenClaw reads from the local server — your real credentials stay isolated.")
    console.print(f"Stored in: [cyan]{LF_ENV}[/] (mode 600)")
    console.print()

    secrets = {}

    # Local account
    import secrets as sec_mod
    local_pass = sec_mod.token_hex(16)
    secrets["LF_LOCAL_USER"] = "odc"
    secrets["LF_LOCAL_PASSWORD"] = local_pass
    console.print(f"  [dim]Generated local account password: {local_pass[:8]}...[/]")

    # Gmail
    console.print()
    console.print("[bold]Gmail IMAP (read your email)[/]")
    console.print("  Requires an App-Specific Password:")
    console.print("  → [link=https://myaccount.google.com/apppasswords]myaccount.google.com/apppasswords[/link]")
    console.print("  → Select app: Mail → Select device: Other → Name it 'OpenDeclawed'")
    help_prompt("create a Gmail app-specific password")

    gmail_enabled = Confirm.ask("  Enable Gmail sync?", default=True)
    secrets["LF_GMAIL_ENABLED"] = str(gmail_enabled).lower()
    if gmail_enabled:
        secrets["LF_GMAIL_USER"] = Prompt.ask("  Gmail address")
        secrets["LF_GMAIL_APP_PASSWORD"] = Prompt.ask("  Gmail app-specific password")

    # iCloud
    console.print()
    console.print("[bold]iCloud Mail (read your email)[/]")
    console.print("  Requires an App-Specific Password:")
    console.print("  → [link=https://appleid.apple.com/account/manage]appleid.apple.com[/link]")
    console.print("  → Sign-In and Security → App-Specific Passwords → Generate")
    help_prompt("create an iCloud app-specific password")

    icloud_enabled = Confirm.ask("  Enable iCloud sync?", default=True)
    secrets["LF_ICLOUD_ENABLED"] = str(icloud_enabled).lower()
    if icloud_enabled:
        secrets["LF_ICLOUD_USER"] = Prompt.ask("  iCloud email (or Apple ID)")
        secrets["LF_ICLOUD_APP_PASSWORD"] = Prompt.ask("  iCloud app-specific password")

    # Google Calendar
    console.print()
    console.print("[bold]Google Calendar (CalDAV sync)[/]")
    console.print("  Requires OAuth2 credentials:")
    console.print("  → [link=https://console.cloud.google.com/apis/credentials]console.cloud.google.com/apis/credentials[/link]")
    console.print("  → Create OAuth 2.0 Client ID → Desktop app")
    console.print("  → Enable Calendar API at [link=https://console.cloud.google.com/apis/library/calendar-json.googleapis.com]APIs & Services[/link]")
    help_prompt("set up Google Calendar OAuth2 for CalDAV")

    gcal_enabled = Confirm.ask("  Enable Google Calendar sync?", default=True)
    secrets["LF_GOOGLE_CALDAV_ENABLED"] = str(gcal_enabled).lower()
    if gcal_enabled:
        secrets["LF_GOOGLE_CLIENT_ID"] = Prompt.ask("  Google OAuth Client ID")
        secrets["LF_GOOGLE_CLIENT_SECRET"] = Prompt.ask("  Google OAuth Client Secret")

    # SMTP relay
    console.print()
    console.print("[bold]Outbound Email (SMTP relay via Gmail)[/]")
    console.print("  Uses the same Gmail app-specific password for sending.")
    if gmail_enabled:
        secrets["LF_SMTP_RELAY_HOST"] = "smtp.gmail.com"
        secrets["LF_SMTP_RELAY_PORT"] = "465"
        secrets["LF_SMTP_RELAY_USER"] = secrets.get("LF_GMAIL_USER", "")
        secrets["LF_SMTP_RELAY_PASSWORD"] = secrets.get("LF_GMAIL_APP_PASSWORD", "")
        console.print("  [dim]Auto-configured from Gmail credentials above.[/]")
    else:
        secrets["LF_SMTP_RELAY_HOST"] = Prompt.ask("  SMTP relay host", default="smtp.gmail.com")
        secrets["LF_SMTP_RELAY_PORT"] = Prompt.ask("  SMTP relay port", default="465")
        secrets["LF_SMTP_RELAY_USER"] = Prompt.ask("  SMTP relay user")
        secrets["LF_SMTP_RELAY_PASSWORD"] = Prompt.ask("  SMTP relay password")

    # Write life-firewall.env (escape $ for Docker Compose env_file format)
    with open(LF_ENV, "w") as f:
        for k, v in secrets.items():
            escaped = v.replace("\\", "\\\\").replace("$", "$$")
            f.write(f"{k}={escaped}\n")
    os.chmod(LF_ENV, 0o600)
    console.print()
    console.print(f"[green]Life-firewall secrets written to {LF_ENV}[/]")


def step_deploy():
    console.rule("[bold]Step 4: Deploy")
    console.print()

    if not Confirm.ask("Ready to deploy the stack?", default=True):
        console.print("[yellow]Skipped deployment. Run scripts/start.sh manually.[/]")
        return

    # Copy config files
    for name in ("openclaw.json", "SOUL.md", "HEARTBEAT.md"):
        src = PROJECT_DIR / name
        dst = CONFIG_DIR / name
        if src.exists() and not dst.exists():
            shutil.copy2(src, dst)
            console.print(f"  Copied {name} → {dst}")

    # Create workspace
    (CONFIG_DIR / "workspace" / "memory").mkdir(parents=True, exist_ok=True)

    # Generate SearXNG runtime secret
    import secrets as sec_mod
    searxng_secret = sec_mod.token_hex(16)
    searxng_template = PROJECT_DIR / "configs" / "searxng-settings.yml"
    searxng_runtime = PROJECT_DIR / "configs" / ".searxng-runtime.yml"
    if searxng_template.exists():
        content = searxng_template.read_text().replace("REPLACE_AT_RUNTIME", searxng_secret)
        searxng_runtime.write_text(content)
        os.chmod(searxng_runtime, 0o600)
        console.print("  Generated SearXNG secret")

    # Docker compose up
    console.print()
    console.print("[cyan]Starting Docker stack...[/]")
    env = os.environ.copy()
    env["SEARXNG_CONFIG"] = str(searxng_runtime)
    # Use OrbStack socket if available
    orbstack_sock = Path.home() / ".orbstack" / "run" / "docker.sock"
    if orbstack_sock.exists():
        env["DOCKER_SOCK"] = str(orbstack_sock)

    result = subprocess.run(
        ["docker", "compose", "up", "-d"],
        cwd=PROJECT_DIR,
        env=env,
        capture_output=True,
        text=True,
        timeout=120,
    )

    if result.returncode == 0:
        console.print("[green]Stack deployed![/]")
    else:
        console.print(f"[red]Deploy failed:[/]\n{result.stderr[:500]}")
        return

    # Wait for health
    console.print("[cyan]Waiting for services...[/]")
    for i in range(30):
        time.sleep(2)
        r = subprocess.run(
            ["docker", "compose", "ps", "--format", "json"],
            cwd=PROJECT_DIR, env=env, capture_output=True, text=True,
        )
        healthy = r.stdout.count('"healthy"')
        if healthy >= 4:
            break

    # Show status
    console.print()
    r = subprocess.run(
        ["docker", "compose", "ps"],
        cwd=PROJECT_DIR, env=env, capture_output=True, text=True,
    )
    console.print(r.stdout)


def step_verify():
    console.rule("[bold]Step 5: Verify")
    console.print()

    checks = [
        ("Ollama", f"curl -sf {OLLAMA_URL}/"),
        ("Gateway", "curl -sf http://localhost:18789/healthz"),
        ("Dozzle", "curl -sf http://localhost:9999/"),
    ]

    for name, cmd in checks:
        try:
            r = subprocess.run(cmd, shell=True, capture_output=True, timeout=5)
            ok = r.returncode == 0
        except Exception:
            ok = False
        console.print(f"  {check_mark(ok)} {name}")

    console.print()
    console.print("[bold]Endpoints:[/]")
    console.print("  Gateway:  [link=http://localhost:18789]http://localhost:18789[/link]")
    console.print("  Dozzle:   [link=http://localhost:9999]http://localhost:9999[/link] (log viewer)")
    console.print("  Ollama:   [link=http://localhost:11434]http://localhost:11434[/link]")


def step_next():
    console.rule("[bold]What's Next")
    console.print()
    console.print(Markdown(textwrap.dedent("""\
    1. **Send a test message** via Slack or Telegram to your bot
    2. **Check Dozzle** at http://localhost:9999 for logs
    3. **Install health cron**: `scripts/install-cron.sh`
    4. **Tune SOUL.md**: after a week, ask your agent to suggest improvements
    5. **Check security**: `docker compose exec openclaw-gateway node dist/index.js security audit --deep`
    """)))
    console.print()


def main():
    banner()

    try:
        ollama_ok = step_prerequisites()
        console.print()
        step_secrets()
        console.print()
        step_life_firewall()
        console.print()
        step_deploy()
        console.print()
        step_verify()
        console.print()
        step_next()
    except KeyboardInterrupt:
        console.print("\n[yellow]Setup cancelled.[/]")
        raise SystemExit(1)

    console.print(Panel("[bold green]Setup complete![/]", border_style="green"))


if __name__ == "__main__":
    main()
