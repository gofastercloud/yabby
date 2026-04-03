#!/usr/bin/env python3
"""OpenDeclawed Setup Wizard — interactive TUI for first-time configuration.

Walks through prerequisites, secret collection, and deployment with
inline help powered by the local Gemma 4 model via Ollama.
"""

import json
import os
import re
import secrets as sec_mod
import shutil
import socket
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

# Known mail providers: domain patterns → (provider name, IMAP host, IMAP port, SMTP host, SMTP port, app password URL, instructions)
MAIL_PROVIDERS = {
    "gmail.com": {
        "name": "Gmail",
        "imap_host": "imap.gmail.com",
        "imap_port": 993,
        "smtp_host": "smtp.gmail.com",
        "smtp_port": 465,
        "caldav_url": "https://apidata.googleusercontent.com/caldav/v2/",
        "caldav_type": "google_calendar",
        "app_password_url": "https://myaccount.google.com/apppasswords",
        "instructions": [
            "1. Go to [link=https://myaccount.google.com/apppasswords]myaccount.google.com/apppasswords[/link]",
            "2. Sign in with your Google account",
            "3. Select app: [bold]Mail[/] → Select device: [bold]Other[/]",
            "4. Name it [cyan]OpenDeclawed[/] → click [bold]Generate[/]",
            "5. Copy the 16-character password (spaces are fine)",
            "",
            "[dim]Requires 2-Factor Authentication to be enabled on your Google account.[/]",
        ],
    },
    "googlemail.com": None,  # alias → resolved to gmail.com
    "icloud.com": {
        "name": "iCloud",
        "imap_host": "imap.mail.me.com",
        "imap_port": 993,
        "smtp_host": "smtp.mail.me.com",
        "smtp_port": 587,
        "caldav_url": "https://caldav.icloud.com/",
        "caldav_type": "caldav",
        "app_password_url": "https://appleid.apple.com/account/manage",
        "instructions": [
            "1. Go to [link=https://appleid.apple.com/account/manage]appleid.apple.com[/link]",
            "2. Sign in → [bold]Sign-In and Security[/]",
            "3. Click [bold]App-Specific Passwords[/]",
            "4. Click [bold]+[/] to generate a new password",
            "5. Name it [cyan]OpenDeclawed[/] → click [bold]Create[/]",
            "6. Copy the password",
        ],
    },
    "me.com": None,  # alias → resolved to icloud.com
    "mac.com": None,  # alias → resolved to icloud.com
    "outlook.com": {
        "name": "Outlook/Microsoft 365",
        "imap_host": "outlook.office365.com",
        "imap_port": 993,
        "smtp_host": "smtp.office365.com",
        "smtp_port": 587,
        "caldav_url": None,  # Microsoft uses EWS/Graph, not CalDAV
        "caldav_type": None,
        "app_password_url": "https://account.live.com/proofs/AppPassword",
        "instructions": [
            "1. Go to [link=https://account.live.com/proofs/AppPassword]account.live.com/proofs/AppPassword[/link]",
            "2. Sign in with your Microsoft account",
            "3. Click [bold]Create a new app password[/]",
            "4. Copy the generated password",
            "",
            "[dim]Requires 2-Step Verification. Microsoft 365 work accounts may need admin approval.[/]",
        ],
    },
    "hotmail.com": None,  # alias → resolved to outlook.com
    "live.com": None,  # alias → resolved to outlook.com
    "yahoo.com": {
        "name": "Yahoo Mail",
        "imap_host": "imap.mail.yahoo.com",
        "imap_port": 993,
        "smtp_host": "smtp.mail.yahoo.com",
        "smtp_port": 465,
        "caldav_url": None,
        "caldav_type": None,
        "app_password_url": "https://login.yahoo.com/account/security/app-passwords",
        "instructions": [
            "1. Go to [link=https://login.yahoo.com/account/security]Yahoo Account Security[/link]",
            "2. Click [bold]Generate app password[/]",
            "3. Select app: [bold]Other[/] → enter [cyan]OpenDeclawed[/]",
            "4. Copy the generated password",
        ],
    },
    "fastmail.com": {
        "name": "Fastmail",
        "imap_host": "imap.fastmail.com",
        "imap_port": 993,
        "smtp_host": "smtp.fastmail.com",
        "smtp_port": 465,
        "caldav_url": "https://caldav.fastmail.com/dav/calendars/",
        "caldav_type": "caldav",
        "app_password_url": "https://www.fastmail.com/settings/security/devicekeys",
        "instructions": [
            "1. Go to [link=https://www.fastmail.com/settings/security/devicekeys]Fastmail App Passwords[/link]",
            "2. Click [bold]New App Password[/]",
            "3. Name it [cyan]OpenDeclawed[/], select [bold]IMAP, SMTP, CalDAV[/]",
            "4. Copy the generated password",
        ],
    },
    "protonmail.com": {
        "name": "ProtonMail",
        "imap_host": "127.0.0.1",
        "imap_port": 1143,
        "smtp_host": "127.0.0.1",
        "smtp_port": 1025,
        "caldav_url": None,
        "caldav_type": None,
        "app_password_url": None,
        "instructions": [
            "[yellow]ProtonMail requires the Proton Bridge app running locally.[/]",
            "1. Install [link=https://proton.me/mail/bridge]Proton Bridge[/link]",
            "2. Sign in and start the bridge",
            "3. Use the bridge's IMAP/SMTP credentials (shown in the bridge app)",
            "4. IMAP: 127.0.0.1:1143 / SMTP: 127.0.0.1:1025",
        ],
    },
    "proton.me": None,  # alias
}

# Canonical domain mapping for aliases
DOMAIN_ALIASES = {
    "googlemail.com": "gmail.com",
    "me.com": "icloud.com",
    "mac.com": "icloud.com",
    "hotmail.com": "outlook.com",
    "live.com": "outlook.com",
    "proton.me": "protonmail.com",
}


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
        answer = re.sub(r"\*.*?\n", "", answer)
        answer = answer.strip()
        if answer:
            console.print(Panel(answer, title="[cyan]Gemma says[/]", border_style="dim"))
        console.print()


def check_mark(ok: bool) -> str:
    return "[green]OK[/]" if ok else "[red]MISSING[/]"


def detect_mail_provider(email: str) -> dict | None:
    """Detect mail provider from email address. Returns provider info dict or None."""
    if "@" not in email:
        return None
    domain = email.split("@", 1)[1].lower()

    # Check aliases first
    canonical = DOMAIN_ALIASES.get(domain, domain)
    provider = MAIL_PROVIDERS.get(canonical)
    if provider is not None:
        return provider

    # Unknown domain — try MX record lookup
    return None


def lookup_mx(domain: str) -> list[str]:
    """Look up MX records for a domain. Returns list of MX hostnames."""
    try:
        import dns.resolver
        answers = dns.resolver.resolve(domain, "MX")
        return [str(r.exchange).rstrip(".").lower() for r in answers]
    except ImportError:
        # dnspython not installed — fall back to dig
        try:
            r = subprocess.run(
                ["dig", "+short", "MX", domain],
                capture_output=True, text=True, timeout=5,
            )
            if r.returncode == 0 and r.stdout.strip():
                return [line.split()[-1].rstrip(".").lower()
                        for line in r.stdout.strip().split("\n") if line.strip()]
        except Exception:
            pass
    except Exception:
        pass
    return []


def guess_provider_from_mx(mx_records: list[str]) -> str | None:
    """Guess the mail provider from MX records."""
    mx_text = " ".join(mx_records)
    if "google" in mx_text or "gmail" in mx_text:
        return "gmail.com"
    if "outlook" in mx_text or "microsoft" in mx_text:
        return "outlook.com"
    if "icloud" in mx_text or "apple" in mx_text or "me.com" in mx_text:
        return "icloud.com"
    if "yahoo" in mx_text:
        return "yahoo.com"
    if "fastmail" in mx_text or "messagingengine" in mx_text:
        return "fastmail.com"
    if "protonmail" in mx_text or "proton" in mx_text:
        return "protonmail.com"
    return None


def configure_email_account(account_num: int) -> dict:
    """Interactive email account configuration with provider detection."""
    console.print(f"\n[bold]Email Account #{account_num}[/]")
    email = Prompt.ask("  Email address")
    if not email or "@" not in email:
        console.print("  [yellow]Skipped (invalid email)[/]")
        return {}

    domain = email.split("@", 1)[1].lower()
    provider = detect_mail_provider(email)

    if provider is None:
        # Try MX lookup
        console.print(f"  [dim]Looking up MX records for {domain}...[/]")
        mx_records = lookup_mx(domain)
        if mx_records:
            console.print(f"  [dim]MX: {', '.join(mx_records[:3])}[/]")
            guessed = guess_provider_from_mx(mx_records)
            if guessed:
                provider = MAIL_PROVIDERS.get(guessed)
                console.print(f"  [cyan]Detected: {provider['name']} (via MX records)[/]")

    if provider:
        console.print(f"  [green]Provider: {provider['name']}[/]")
        console.print()

        # Show instructions
        console.print("  [bold]How to get an App-Specific Password:[/]")
        for line in provider["instructions"]:
            console.print(f"    {line}")
        console.print()

        help_prompt(f"create an app-specific password for {provider['name']}")

        access = Prompt.ask(
            "  Access level",
            choices=["read-only", "read-write"],
            default="read-only",
        )

        password = Prompt.ask("  App-specific password", password=True)

        result = {
            "email": email,
            "provider": provider["name"],
            "imap_host": provider["imap_host"],
            "imap_port": provider["imap_port"],
            "smtp_host": provider["smtp_host"],
            "smtp_port": provider["smtp_port"],
            "password": password,
            "access": access,
            "caldav_url": provider.get("caldav_url"),
            "caldav_type": provider.get("caldav_type"),
        }
        return result

    # Unknown provider — generic IMAP/SMTP setup
    console.print(f"  [yellow]Unknown provider for {domain}[/]")
    if mx_records:
        console.print(f"  [dim]MX records: {', '.join(mx_records[:3])}[/]")
    console.print()
    console.print("  [bold]Generic IMAP/SMTP Setup[/]")
    console.print("  You'll need your mail provider's IMAP and SMTP server details.")
    console.print("  Check your provider's help docs for 'app-specific password' or 'IMAP access'.")
    console.print()

    help_prompt(f"find IMAP and SMTP settings for {domain}")

    access = Prompt.ask(
        "  Access level",
        choices=["read-only", "read-write"],
        default="read-only",
    )
    imap_host = Prompt.ask("  IMAP server hostname", default=f"imap.{domain}")
    imap_port = int(Prompt.ask("  IMAP port", default="993"))
    smtp_host = Prompt.ask("  SMTP server hostname", default=f"smtp.{domain}")
    smtp_port = int(Prompt.ask("  SMTP port", default="465"))
    password = Prompt.ask("  Password (app-specific if available)", password=True)

    return {
        "email": email,
        "provider": f"Generic ({domain})",
        "imap_host": imap_host,
        "imap_port": imap_port,
        "smtp_host": smtp_host,
        "smtp_port": smtp_port,
        "password": password,
        "access": access,
        "caldav_url": None,
        "caldav_type": None,
    }


def configure_calendar_account(account_num: int, email_accounts: list[dict]) -> dict:
    """Interactive calendar account configuration."""
    console.print(f"\n[bold]Calendar Account #{account_num}[/]")

    # Check if any email accounts have CalDAV
    caldav_capable = [a for a in email_accounts if a.get("caldav_url")]
    if caldav_capable:
        console.print("  [dim]Calendars detected from your email accounts:[/]")
        for a in caldav_capable:
            console.print(f"    • {a['provider']} ({a['email']})")
        if Confirm.ask("  Use calendar from an existing email account?", default=True):
            if len(caldav_capable) == 1:
                acct = caldav_capable[0]
            else:
                choices = [a["email"] for a in caldav_capable]
                chosen = Prompt.ask("  Which account?", choices=choices)
                acct = next(a for a in caldav_capable if a["email"] == chosen)
            return {
                "email": acct["email"],
                "provider": acct["provider"],
                "caldav_url": acct["caldav_url"],
                "caldav_type": acct["caldav_type"],
                "password": acct["password"],
                "access": Prompt.ask("  Calendar access", choices=["read-only", "read-write"], default="read-only"),
            }

    # Manual CalDAV setup
    console.print("  [bold]Manual CalDAV Setup[/]")
    caldav_url = Prompt.ask("  CalDAV URL")
    username = Prompt.ask("  CalDAV username")
    password = Prompt.ask("  CalDAV password", password=True)
    access = Prompt.ask("  Access", choices=["read-only", "read-write"], default="read-only")
    return {
        "email": username,
        "provider": "Custom CalDAV",
        "caldav_url": caldav_url,
        "caldav_type": "caldav",
        "password": password,
        "access": access,
    }


def step_prerequisites():
    console.rule("[bold]Step 1: Prerequisites")
    console.print()

    checks = []
    ollama_ok = shutil.which("ollama") is not None
    checks.append(("Ollama", ollama_ok, "brew install ollama"))

    ollama_running = False
    try:
        urlopen(f"{OLLAMA_URL}/", timeout=3)
        ollama_running = True
    except Exception:
        pass
    checks.append(("Ollama server", ollama_running, "ollama serve (or scripts/start.sh)"))

    model_ok = False
    if ollama_running:
        try:
            with urlopen(f"{OLLAMA_URL}/api/tags", timeout=5) as resp:
                tags = json.loads(resp.read())
                model_ok = any(m.get("name", "").startswith(OLLAMA_MODEL) for m in tags.get("models", []))
        except Exception:
            pass
    checks.append(("Gemma 4 model", model_ok, f"ollama pull gemma4:26b && ollama create {OLLAMA_MODEL} -f configs/Modelfile"))

    docker_ok = shutil.which("docker") is not None
    checks.append(("Docker/OrbStack", docker_ok, "Install OrbStack from orbstack.dev"))

    docker_running = False
    if docker_ok:
        try:
            r = subprocess.run(["docker", "info"], capture_output=True, timeout=5)
            docker_running = r.returncode == 0
        except Exception:
            pass
    checks.append(("Docker daemon", docker_running, "Open OrbStack app"))

    uv_ok = shutil.which("uv") is not None
    checks.append(("uv (Python)", uv_ok, "brew install uv"))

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
    console.rule("[bold]Step 2: OpenClaw Secrets (Messaging Channels)")
    console.print()
    console.print("These credentials are for the [bold]OpenClaw gateway[/] — messaging channels only.")
    console.print("Email and calendar are configured separately in Step 3 (life-firewall).")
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
    gateway_token = sec_mod.token_hex(32)
    secrets["OPENCLAW_GATEWAY_TOKEN"] = gateway_token
    console.print(f"  [dim]Generated gateway token: {gateway_token[:8]}...[/]")

    # Slack webhook (optional)
    console.print()
    console.print("[bold]Slack Webhook (optional)[/] — for health check alerts")
    val = Prompt.ask("  Slack webhook URL", default="")
    secrets["SLACK_WEBHOOK_URL"] = val

    write_env_file(ODC_ENV, secrets)
    console.print(f"\n[green]Secrets written to {ODC_ENV}[/]")


def step_life_firewall():
    console.rule("[bold]Step 3: Life-Firewall (Email & Calendar Bridge)")
    console.print()
    console.print(
        Panel(
            "[bold]How it works:[/]\n"
            "The life-firewall syncs your email and calendar into a local Stalwart server.\n"
            "OpenClaw reads from the local server — your real credentials stay [bold]isolated[/].\n"
            "Your passwords never leave this container.",
            border_style="cyan",
        )
    )
    console.print(f"Stored in: [cyan]{LF_ENV}[/] (mode 600)")
    console.print()

    secrets = {}

    # Local account for OpenClaw
    local_pass = sec_mod.token_hex(16)
    secrets["LF_LOCAL_USER"] = "odc"
    secrets["LF_LOCAL_PASSWORD"] = local_pass
    console.print(f"  [dim]Generated local account password for OpenClaw agent[/]")

    # --- Email Accounts ---
    console.print()
    console.rule("[bold]Email Accounts", style="dim")
    console.print()
    console.print("Add your email accounts. The agent will get [bold]read-only[/] access by default.")
    console.print("Enter a blank email address when done adding accounts.")
    console.print()

    email_accounts = []
    account_num = 1
    while True:
        acct = configure_email_account(account_num)
        if not acct:
            break
        email_accounts.append(acct)
        account_num += 1
        if not Confirm.ask("\n  Add another email account?", default=False):
            break

    # Show summary
    if email_accounts:
        console.print()
        table = Table(title="Email Accounts", show_header=True)
        table.add_column("Email", style="bold")
        table.add_column("Provider")
        table.add_column("Access")
        table.add_column("IMAP")
        for a in email_accounts:
            table.add_row(a["email"], a["provider"], a["access"], f"{a['imap_host']}:{a['imap_port']}")
        console.print(table)

    # Map accounts to env vars (support up to 5 accounts)
    for i, acct in enumerate(email_accounts):
        prefix = f"LF_EMAIL_{i+1}"
        secrets[f"{prefix}_ENABLED"] = "true"
        secrets[f"{prefix}_USER"] = acct["email"]
        secrets[f"{prefix}_PASSWORD"] = acct["password"]
        secrets[f"{prefix}_IMAP_HOST"] = acct["imap_host"]
        secrets[f"{prefix}_IMAP_PORT"] = str(acct["imap_port"])
        secrets[f"{prefix}_ACCESS"] = acct["access"]

    # Also set legacy vars for Gmail/iCloud (fetchmail compatibility)
    gmail_accounts = [a for a in email_accounts if "gmail" in a.get("imap_host", "")]
    icloud_accounts = [a for a in email_accounts if "me.com" in a.get("imap_host", "") or "icloud" in a.get("imap_host", "")]

    if gmail_accounts:
        secrets["LF_GMAIL_ENABLED"] = "true"
        secrets["LF_GMAIL_USER"] = gmail_accounts[0]["email"]
        secrets["LF_GMAIL_APP_PASSWORD"] = gmail_accounts[0]["password"]
    else:
        secrets["LF_GMAIL_ENABLED"] = "false"

    if icloud_accounts:
        secrets["LF_ICLOUD_ENABLED"] = "true"
        secrets["LF_ICLOUD_USER"] = icloud_accounts[0]["email"]
        secrets["LF_ICLOUD_APP_PASSWORD"] = icloud_accounts[0]["password"]
    else:
        secrets["LF_ICLOUD_ENABLED"] = "false"

    # --- Calendar Accounts ---
    console.print()
    console.rule("[bold]Calendar Accounts", style="dim")
    console.print()

    calendar_accounts = []
    caldav_capable = [a for a in email_accounts if a.get("caldav_url")]

    if caldav_capable:
        console.print("  Calendars available from your email accounts:")
        for a in caldav_capable:
            console.print(f"    • {a['provider']} ({a['email']})")

        for a in caldav_capable:
            if Confirm.ask(f"  Sync {a['provider']} calendar?", default=True):
                access = Prompt.ask(
                    f"  {a['provider']} calendar access",
                    choices=["read-only", "read-write"],
                    default="read-only",
                )
                calendar_accounts.append({**a, "access": access})
    else:
        console.print("  [dim]No CalDAV-capable email accounts detected.[/]")

    if Confirm.ask("\n  Add a standalone CalDAV calendar?", default=False):
        cal = configure_calendar_account(len(calendar_accounts) + 1, email_accounts)
        if cal:
            calendar_accounts.append(cal)

    # Google Calendar OAuth (if Google account detected)
    google_cals = [c for c in calendar_accounts if c.get("caldav_type") == "google_calendar"]
    if google_cals:
        console.print()
        console.print("[bold]Google Calendar OAuth2[/]")
        console.print("  Google Calendar requires OAuth2 for CalDAV access:")
        console.print("  → [link=https://console.cloud.google.com/apis/credentials]console.cloud.google.com/apis/credentials[/link]")
        console.print("  → Create OAuth 2.0 Client ID → Desktop app")
        console.print("  → Enable Calendar API")
        help_prompt("set up Google Calendar OAuth2 for CalDAV")

        secrets["LF_GOOGLE_CALDAV_ENABLED"] = "true"
        secrets["LF_GOOGLE_CLIENT_ID"] = Prompt.ask("  Google OAuth Client ID")
        secrets["LF_GOOGLE_CLIENT_SECRET"] = Prompt.ask("  Google OAuth Client Secret", password=True)
    else:
        secrets["LF_GOOGLE_CALDAV_ENABLED"] = "false"

    # --- SMTP Relay (outbound email) ---
    console.print()
    console.rule("[bold]Outbound Email", style="dim")
    rw_accounts = [a for a in email_accounts if a["access"] == "read-write"]
    if rw_accounts:
        relay = rw_accounts[0]
        secrets["LF_SMTP_RELAY_HOST"] = relay["smtp_host"]
        secrets["LF_SMTP_RELAY_PORT"] = str(relay["smtp_port"])
        secrets["LF_SMTP_RELAY_USER"] = relay["email"]
        secrets["LF_SMTP_RELAY_PASSWORD"] = relay["password"]
        console.print(f"  [dim]Auto-configured SMTP relay via {relay['provider']} ({relay['email']})[/]")
    elif email_accounts:
        relay = email_accounts[0]
        secrets["LF_SMTP_RELAY_HOST"] = relay["smtp_host"]
        secrets["LF_SMTP_RELAY_PORT"] = str(relay["smtp_port"])
        secrets["LF_SMTP_RELAY_USER"] = relay["email"]
        secrets["LF_SMTP_RELAY_PASSWORD"] = relay["password"]
        console.print(f"  [dim]Auto-configured SMTP relay via {relay['provider']} ({relay['email']})[/]")
        console.print("  [yellow]Note: This account is read-only. Outbound email may require read-write access.[/]")
    else:
        secrets["LF_SMTP_RELAY_HOST"] = "smtp.gmail.com"
        secrets["LF_SMTP_RELAY_PORT"] = "465"
        secrets["LF_SMTP_RELAY_USER"] = ""
        secrets["LF_SMTP_RELAY_PASSWORD"] = ""
        console.print("  [dim]No email accounts configured — SMTP relay not set up.[/]")

    write_env_file(LF_ENV, secrets)
    console.print(f"\n[green]Life-firewall secrets written to {LF_ENV}[/]")


def write_env_file(path: Path, secrets: dict):
    """Write secrets to an env file with proper escaping."""
    tmp = path.with_suffix(".tmp")
    with open(tmp, "w") as f:
        for k, v in secrets.items():
            escaped = str(v).replace("\\", "\\\\").replace("$", "$$")
            f.write(f"{k}={escaped}\n")
    os.chmod(tmp, 0o600)
    os.rename(tmp, path)  # Atomic replace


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
    orbstack_sock = Path.home() / ".orbstack" / "run" / "docker.sock"
    if orbstack_sock.exists():
        env["DOCKER_SOCK"] = str(orbstack_sock)

    result = subprocess.run(
        ["docker", "compose", "up", "-d"],
        cwd=PROJECT_DIR,
        env=env,
        capture_output=True,
        text=True,
        timeout=180,
    )

    if result.returncode == 0:
        console.print("[green]Stack deployed![/]")
    else:
        console.print(f"[red]Deploy failed:[/]\n{result.stderr[:500]}")
        return

    # Wait for health
    console.print("[cyan]Waiting for services...[/]")
    for _ in range(45):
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
        ("Ollama", ["curl", "-sf", f"{OLLAMA_URL}/"]),
        ("Gateway", ["curl", "-sf", "http://localhost:18789/healthz"]),
        ("Dozzle", ["curl", "-sf", "http://localhost:9999/"]),
    ]

    for name, cmd in checks:
        try:
            r = subprocess.run(cmd, capture_output=True, timeout=5)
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
        step_prerequisites()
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
