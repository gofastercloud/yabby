#!/usr/bin/env python3
"""
OpenDeclawed interactive pre-deploy setup script.

Runs preflight checks, collects configuration interactively,
stores secrets in AWS Secrets Manager, and merges non-secret
values into cdk.json context.

Requirements: Python 3.11+, boto3 (install via uv).
Usage:        uv run setup.py
"""

import getpass
import imaplib
import json
import os
import re
import shutil
import signal
import ssl
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path

# ---------------------------------------------------------------------------
# ANSI helpers
# ---------------------------------------------------------------------------
GREEN = "\033[32m"
RED = "\033[31m"
YELLOW = "\033[33m"
CYAN = "\033[36m"
BOLD = "\033[1m"
RESET = "\033[0m"

CHECK = f"{GREEN}\u2713{RESET}"
CROSS = f"{RED}\u2717{RESET}"
WARN = f"{YELLOW}\u26a0{RESET}"


def ok(msg: str) -> None:
    print(f"  {CHECK} {msg}")


def fail(msg: str) -> None:
    print(f"  {CROSS} {msg}")


def warn(msg: str) -> None:
    print(f"  {WARN} {msg}")


def heading(msg: str) -> None:
    print(f"\n{BOLD}{CYAN}{'=' * 60}{RESET}")
    print(f"{BOLD}{CYAN}  {msg}{RESET}")
    print(f"{BOLD}{CYAN}{'=' * 60}{RESET}\n")


def subheading(msg: str) -> None:
    print(f"\n{BOLD}--- {msg} ---{RESET}\n")


def abort(msg: str) -> None:
    fail(msg)
    sys.exit(1)


# ---------------------------------------------------------------------------
# Graceful Ctrl+C
# ---------------------------------------------------------------------------
def _sigint_handler(_sig, _frame):
    print(f"\n\n{YELLOW}Setup cancelled by user.{RESET}")
    sys.exit(130)


signal.signal(signal.SIGINT, _sigint_handler)

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------
ROOT = Path(__file__).resolve().parent
CDK_JSON_PATH = ROOT / "cdk.json"
CONFIG_YAML_PATH = ROOT / "config.yaml"

REQUIRED_REGION = "ap-southeast-2"
DEFAULT_BEDROCK_MODEL = "anthropic.claude-sonnet-4-6"


def _load_cdk_context() -> dict:
    """Load context values from cdk.json if it exists."""
    if CDK_JSON_PATH.exists():
        with open(CDK_JSON_PATH) as f:
            return json.load(f).get("context", {})
    return {}


def _get_account_id(session) -> str:
    """Get account ID from cdk.json context, falling back to the current STS session."""
    ctx = _load_cdk_context()
    if ctx.get("account_id"):
        return ctx["account_id"]
    sts = session.client("sts")
    return sts.get_caller_identity()["Account"]


def _get_domain(key: str = "domain_fqdn", default: str = "claw.threatkrew.io") -> str:
    """Get a domain value from cdk.json context."""
    ctx = _load_cdk_context()
    return ctx.get(key, default)

SECRETS_MAP = {
    "/openclaw/owner/email": None,
    "/openclaw/owner/mobile": None,
    "/openclaw/cognito/google-client-secret": None,
    "/openclaw/slack/bot-token": None,
    "/openclaw/gmail/imap-password": None,
    "/openclaw/caldav/credentials": None,
    "/openclaw/gdrive/oauth-token": None,
    "/openclaw/telegram/bot-token": None,
}


# ---------------------------------------------------------------------------
# Utility
# ---------------------------------------------------------------------------
def prompt(label: str, default: str = "", secret: bool = False,
           validator=None, error_msg: str = "Invalid input.") -> str:
    """Prompt with optional default, secret masking, and validation."""
    while True:
        suffix = f" [{default}]" if default else ""
        prompt_str = f"  {label}{suffix}: "
        if secret:
            value = getpass.getpass(prompt_str)
        else:
            value = input(prompt_str)
        value = value.strip() or default
        if validator and not validator(value):
            fail(error_msg)
            continue
        if not value:
            fail("Value cannot be empty.")
            continue
        return value


def confirm(label: str, default: bool = True) -> bool:
    choices = "Y/n" if default else "y/N"
    answer = input(f"  {label} [{choices}]: ").strip().lower()
    if not answer:
        return default
    return answer in ("y", "yes")


def run_cmd(cmd: list[str], capture: bool = True, check: bool = True):
    """Run a subprocess, return CompletedProcess."""
    return subprocess.run(
        cmd, capture_output=capture, text=True, check=check
    )


def cmd_exists(name: str) -> bool:
    return shutil.which(name) is not None


def version_tuple(ver_str: str) -> tuple[int, ...]:
    """Extract major.minor.patch from a version string."""
    match = re.search(r"(\d+)\.(\d+)\.?(\d*)", ver_str)
    if not match:
        return (0, 0, 0)
    return tuple(int(x) for x in match.groups() if x)


# ---------------------------------------------------------------------------
# Preflight checks
# ---------------------------------------------------------------------------
def preflight_aws(session) -> dict:
    """Verify AWS CLI / credentials / region. Returns caller identity."""
    subheading("AWS Credentials")

    try:
        sts = session.client("sts")
        identity = sts.get_caller_identity()
        ok(f"Authenticated as {identity['Arn']}")
    except Exception as exc:
        abort(f"AWS credentials invalid: {exc}")

    account = identity["Account"]
    expected_account = _load_cdk_context().get("account_id")
    if expected_account and account != expected_account:
        warn(f"Account is {account} (expected {expected_account}) -- continuing")
    else:
        ok(f"Account ID: {account}")

    if session.region_name != REQUIRED_REGION:
        abort(
            f"Region is {session.region_name}, must be {REQUIRED_REGION}. "
            "Set AWS_DEFAULT_REGION or aws configure."
        )
    ok(f"Region: {session.region_name}")

    return identity


def preflight_cdk_bootstrap(session):
    subheading("CDK Bootstrap")
    ssm = session.client("ssm")
    try:
        resp = ssm.get_parameter(Name="/cdk-bootstrap/hnb659fds/version")
        version = resp["Parameter"]["Value"]
        ok(f"CDK bootstrapped (version {version})")
    except ssm.exceptions.ParameterNotFound:
        account = session.client("sts").get_caller_identity()["Account"]
        abort(
            "CDK is not bootstrapped in this account/region. Run:\n"
            f"  cdk bootstrap aws://{account}/{REQUIRED_REGION}"
        )
    except Exception as exc:
        abort(f"Could not check CDK bootstrap: {exc}")


def preflight_python():
    subheading("Python")
    vi = sys.version_info
    if vi >= (3, 11):
        ok(f"Python {vi.major}.{vi.minor}.{vi.micro}")
    else:
        abort(f"Python 3.11+ required, found {vi.major}.{vi.minor}.{vi.micro}")


def preflight_node():
    subheading("Node.js")
    if not cmd_exists("node"):
        abort("Node.js not found. Install Node.js 18+.")
    result = run_cmd(["node", "--version"], check=False)
    ver = version_tuple(result.stdout.strip())
    if ver[0] >= 18:
        ok(f"Node.js {result.stdout.strip()}")
    else:
        abort(f"Node.js 18+ required, found {result.stdout.strip()}")


def preflight_pnpm():
    subheading("pnpm")
    if not cmd_exists("pnpm"):
        abort("pnpm not found. Install via: npm install -g pnpm")
    result = run_cmd(["pnpm", "--version"], check=False)
    ok(f"pnpm {result.stdout.strip()}")


def preflight_route53(session):
    subheading("Route53 Hosted Zone")
    hosted_zone = _get_domain("hosted_zone_name")
    ok(f"Hosted zone {hosted_zone} will be created by CDK (FoundationStack)")
    parent_zone = ".".join(hosted_zone.split(".")[1:]) if "." in hosted_zone else hosted_zone
    warn(f"After first deploy, delegate NS records from your parent DNS ({parent_zone})")


def preflight_bedrock(session):
    subheading("Bedrock Model Access")
    bedrock = session.client("bedrock")
    try:
        resp = bedrock.list_foundation_models(
            byProvider="Anthropic",
            byOutputModality="TEXT",
        )
        model_ids = [m["modelId"] for m in resp.get("modelSummaries", [])]
        if DEFAULT_BEDROCK_MODEL in model_ids:
            ok(f"Model available: {DEFAULT_BEDROCK_MODEL}")
        else:
            warn(
                f"Model {DEFAULT_BEDROCK_MODEL} not found in Bedrock model list.\n"
                "    Ensure model access is enabled in the AWS Console under\n"
                "    Bedrock > Model access."
            )
    except Exception as exc:
        warn(f"Bedrock check failed (non-fatal): {exc}")


def preflight_sns_sandbox(session):
    subheading("SNS SMS Sandbox")
    sns = session.client("sns")
    try:
        resp = sns.get_sms_sandbox_account_status()
        in_sandbox = resp.get("IsInSandbox", True)
        if in_sandbox:
            warn(
                "SNS SMS is in SANDBOX mode. SMS will only reach verified numbers.\n"
                "    Request production access via AWS Console > SNS > Text messaging."
            )
        else:
            ok("SNS SMS: production access enabled")
        return in_sandbox
    except Exception as exc:
        warn(f"Could not check SNS sandbox status: {exc}")
        return True


def preflight_github():
    subheading("GitHub Repository")
    url = "https://api.github.com/repos/gofastercloud/OpenDeclawed"
    req = urllib.request.Request(url, method="GET")
    req.add_header("Accept", "application/vnd.github.v3+json")
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            if resp.status == 200:
                ok("GitHub repo gofastercloud/OpenDeclawed is accessible")
            else:
                warn(f"GitHub API returned status {resp.status}")
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            warn("GitHub repo gofastercloud/OpenDeclawed not found (private or missing)")
        else:
            warn(f"GitHub check failed: HTTP {exc.code}")
    except Exception as exc:
        warn(f"GitHub check failed: {exc}")


def run_all_preflight(session) -> dict:
    """Run all preflight checks. Returns context dict."""
    heading("Preflight Checks")
    identity = preflight_aws(session)
    preflight_cdk_bootstrap(session)
    preflight_python()
    preflight_node()
    preflight_pnpm()
    preflight_route53(session)
    preflight_bedrock(session)
    sns_sandbox = preflight_sns_sandbox(session)
    preflight_github()
    print()
    ok("All preflight checks passed.\n")
    return {"sns_sandbox": sns_sandbox, "identity": identity}


# ---------------------------------------------------------------------------
# Validators
# ---------------------------------------------------------------------------
def validate_email(val: str) -> bool:
    return bool(re.match(r"^[^@\s]+@[^@\s]+\.[^@\s]+$", val))


def validate_e164(val: str) -> bool:
    return bool(re.match(r"^\+\d{7,15}$", val))


def validate_nonempty(val: str) -> bool:
    return len(val.strip()) > 0


def validate_xoxb(val: str) -> bool:
    return val.startswith("xoxb-")


def validate_json(val: str) -> bool:
    try:
        json.loads(val)
        return True
    except (json.JSONDecodeError, TypeError):
        return False


# ---------------------------------------------------------------------------
# Connection testers
# ---------------------------------------------------------------------------
def test_imap(address: str, password: str) -> bool:
    """Test Gmail IMAP login."""
    print("    Testing IMAP connection...", end=" ", flush=True)
    try:
        ctx = ssl.create_default_context()
        conn = imaplib.IMAP4_SSL("imap.gmail.com", 993, ssl_context=ctx)
        conn.login(address, password)
        conn.logout()
        print(f"{GREEN}OK{RESET}")
        return True
    except imaplib.IMAP4.error as exc:
        print(f"{RED}FAILED{RESET}")
        fail(f"IMAP login failed: {exc}")
        return False
    except Exception as exc:
        print(f"{RED}FAILED{RESET}")
        fail(f"IMAP connection error: {exc}")
        return False


def test_caldav(username: str, password: str) -> bool:
    """Test iCloud CalDAV with PROPFIND."""
    print("    Testing CalDAV connection...", end=" ", flush=True)
    url = "https://caldav.icloud.com"
    req = urllib.request.Request(url, method="PROPFIND")
    # Basic auth
    import base64
    credentials = base64.b64encode(f"{username}:{password}".encode()).decode()
    req.add_header("Authorization", f"Basic {credentials}")
    req.add_header("Depth", "0")
    req.add_header("Content-Type", "application/xml")
    body = (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<d:propfind xmlns:d="DAV:">'
        "<d:prop><d:current-user-principal/></d:prop>"
        "</d:propfind>"
    )
    req.data = body.encode("utf-8")
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            if resp.status in (200, 207):
                print(f"{GREEN}OK{RESET}")
                return True
            else:
                print(f"{RED}FAILED{RESET}")
                fail(f"CalDAV returned HTTP {resp.status}")
                return False
    except urllib.error.HTTPError as exc:
        # 207 Multi-Status is success for PROPFIND
        if exc.code == 207:
            print(f"{GREEN}OK{RESET}")
            return True
        print(f"{RED}FAILED{RESET}")
        fail(f"CalDAV returned HTTP {exc.code}")
        return False
    except Exception as exc:
        print(f"{RED}FAILED{RESET}")
        fail(f"CalDAV connection error: {exc}")
        return False


def test_slack_token(token: str) -> bool:
    """Test Slack bot token via auth.test."""
    print("    Testing Slack token...", end=" ", flush=True)
    url = "https://slack.com/api/auth.test"
    req = urllib.request.Request(url, method="POST")
    req.add_header("Authorization", f"Bearer {token}")
    req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            data = json.loads(resp.read().decode())
            if data.get("ok"):
                print(f"{GREEN}OK{RESET} (team: {data.get('team', 'unknown')})")
                return True
            else:
                print(f"{RED}FAILED{RESET}")
                fail(f"Slack auth.test error: {data.get('error', 'unknown')}")
                return False
    except Exception as exc:
        print(f"{RED}FAILED{RESET}")
        fail(f"Slack connection error: {exc}")
        return False


# ---------------------------------------------------------------------------
# Secrets Manager helpers
# ---------------------------------------------------------------------------
def secret_exists(sm_client, name: str) -> bool:
    try:
        sm_client.describe_secret(SecretId=name)
        return True
    except sm_client.exceptions.ResourceNotFoundException:
        return False
    except Exception:
        return False


def store_secret(sm_client, name: str, value: str, description: str = "") -> None:
    """Create or update a Secrets Manager secret."""
    if secret_exists(sm_client, name):
        if not confirm(f"Secret {name} already exists. Overwrite?", default=False):
            warn(f"Skipping {name}")
            return
        sm_client.update_secret(SecretId=name, SecretString=value)
        ok(f"Updated secret: {name}")
    else:
        sm_client.create_secret(
            Name=name,
            SecretString=value,
            Description=description or f"OpenDeclawed: {name}",
        )
        ok(f"Created secret: {name}")


# ---------------------------------------------------------------------------
# Interactive data collection
# ---------------------------------------------------------------------------
def collect_data(session) -> dict:
    """Interactively collect all setup values. Returns dict of collected data."""
    heading("Interactive Configuration")
    data = {}

    # --- Owner ---
    subheading("Owner Details")
    data["owner_email"] = prompt(
        "Owner email",
        validator=validate_email,
        error_msg="Invalid email format.",
    )
    data["owner_mobile"] = prompt(
        "Owner mobile (E.164, e.g. +61412345678)",
        validator=validate_e164,
        error_msg="Must start with + followed by 7-15 digits.",
    )

    # --- Google OAuth ---
    subheading("Google OAuth (Cognito IdP)")
    data["google_client_id"] = prompt(
        "Google OAuth Client ID",
        validator=validate_nonempty,
        error_msg="Client ID cannot be empty.",
    )
    data["google_client_secret"] = prompt(
        "Google OAuth Client Secret",
        secret=True,
        validator=validate_nonempty,
        error_msg="Client secret cannot be empty.",
    )

    # --- Gmail IMAP ---
    subheading("Gmail IMAP")
    data["gmail_address"] = prompt(
        "Gmail address",
        validator=validate_email,
        error_msg="Invalid email format.",
    )
    while True:
        data["gmail_imap_password"] = prompt(
            "Gmail app-specific password",
            secret=True,
            validator=validate_nonempty,
            error_msg="Password cannot be empty.",
        )
        if test_imap(data["gmail_address"], data["gmail_imap_password"]):
            break
        if not confirm("Retry Gmail IMAP credentials?"):
            abort("Valid Gmail IMAP credentials are required.")

    # --- iCloud CalDAV ---
    subheading("iCloud CalDAV")
    data["caldav_username"] = prompt(
        "iCloud email (CalDAV username)",
        validator=validate_email,
        error_msg="Invalid email format.",
    )
    while True:
        data["caldav_password"] = prompt(
            "iCloud app-specific password",
            secret=True,
            validator=validate_nonempty,
            error_msg="Password cannot be empty.",
        )
        if test_caldav(data["caldav_username"], data["caldav_password"]):
            break
        if not confirm("Retry CalDAV credentials?"):
            abort("Valid CalDAV credentials are required.")

    # --- Google Drive OAuth ---
    subheading("Google Drive OAuth Token")
    print("  Paste the JSON OAuth token (single line):")
    while True:
        data["gdrive_oauth_token"] = prompt(
            "OAuth token JSON",
            secret=True,
            validator=validate_json,
            error_msg="Must be valid JSON.",
        )
        break

    # --- Slack ---
    subheading("Slack Bot")
    while True:
        data["slack_bot_token"] = prompt(
            "Slack bot token (xoxb-...)",
            secret=True,
            validator=validate_xoxb,
            error_msg="Must start with xoxb-",
        )
        if test_slack_token(data["slack_bot_token"]):
            break
        if not confirm("Retry Slack token?"):
            abort("Valid Slack bot token is required.")

    data["slack_channel"] = prompt(
        "Slack channel for health digest + interaction (e.g. #openclaw)",
        validator=validate_nonempty,
        error_msg="Channel name cannot be empty.",
    )

    # --- Telegram ---
    subheading("Telegram")
    data["telegram_bot_token"] = prompt(
        "Telegram bot token (from @BotFather)",
        secret=True,
        validator=validate_nonempty,
        error_msg="Bot token cannot be empty.",
    )
    data["telegram_chat_id"] = prompt(
        "Telegram chat ID (get via @userinfobot)",
        validator=validate_nonempty,
        error_msg="Chat ID cannot be empty.",
    )

    # --- Bedrock model ---
    subheading("Bedrock Model")
    data["bedrock_model_id"] = prompt(
        "Bedrock model ID",
        default=DEFAULT_BEDROCK_MODEL,
        validator=validate_nonempty,
        error_msg="Model ID cannot be empty.",
    )

    return data


# ---------------------------------------------------------------------------
# Post-collection: cdk.json + Secrets Manager
# ---------------------------------------------------------------------------
def update_cdk_json(data: dict) -> None:
    """Merge collected non-secret values into cdk.json context."""
    subheading("Updating cdk.json")

    if CDK_JSON_PATH.exists():
        with open(CDK_JSON_PATH) as f:
            cdk = json.load(f)
    else:
        cdk = {"app": "python3 app.py", "context": {}}

    ctx = cdk.setdefault("context", {})

    # Non-secret values that belong in CDK context
    ctx["owner_email"] = data["owner_email"]
    ctx["owner_mobile"] = data["owner_mobile"]
    ctx["google_client_id"] = data["google_client_id"]
    ctx["gmail_address"] = data["gmail_address"]
    ctx["caldav_username"] = data["caldav_username"]
    ctx["caldav_server"] = "https://caldav.icloud.com"
    ctx["slack_channel"] = data["slack_channel"]
    ctx["telegram_chat_id"] = data["telegram_chat_id"]
    ctx["bedrock_model_id"] = data["bedrock_model_id"]
    ctx["bedrock_inference_profile"] = f"au.{data['bedrock_model_id']}"

    with open(CDK_JSON_PATH, "w") as f:
        json.dump(cdk, f, indent=2)
        f.write("\n")

    ok(f"cdk.json updated: {CDK_JSON_PATH}")


def store_all_secrets(session, data: dict) -> None:
    """Create/update all Secrets Manager entries."""
    subheading("Storing Secrets in AWS Secrets Manager")

    sm = session.client("secretsmanager")

    secrets = [
        (
            "/openclaw/owner/email",
            data["owner_email"],
            "Owner email for Cognito allowlist",
        ),
        (
            "/openclaw/owner/mobile",
            data["owner_mobile"],
            "Owner mobile for SNS SMS alerts",
        ),
        (
            "/openclaw/cognito/google-client-secret",
            data["google_client_secret"],
            "Google OAuth client secret for Cognito",
        ),
        (
            "/openclaw/slack/bot-token",
            data["slack_bot_token"],
            "Slack bot token",
        ),
        (
            "/openclaw/gmail/imap-password",
            data["gmail_imap_password"],
            "Gmail app-specific password for IMAP",
        ),
        (
            "/openclaw/caldav/credentials",
            json.dumps({
                "username": data["caldav_username"],
                "password": data["caldav_password"],
                "server": "https://caldav.icloud.com",
            }),
            "iCloud CalDAV credentials (JSON)",
        ),
        (
            "/openclaw/gdrive/oauth-token",
            data["gdrive_oauth_token"],
            "Google Drive OAuth token (JSON)",
        ),
        (
            "/openclaw/telegram/bot-token",
            data["telegram_bot_token"],
            "Telegram bot token from @BotFather",
        ),
    ]

    for name, value, description in secrets:
        store_secret(sm, name, value, description)

    print()
    ok("All secrets stored.")


# ---------------------------------------------------------------------------
# Manual steps checklist
# ---------------------------------------------------------------------------
def print_manual_steps(sns_sandbox: bool, data: dict) -> None:
    heading("Manual Steps Required")

    domain_fqdn = _get_domain()
    redirect_uri = f"https://{domain_fqdn}/oauth2/idpresponse"

    steps = [
        (
            "Google Cloud Console",
            [
                "Go to APIs & Services > Credentials > OAuth 2.0 Client IDs",
                "Configure the OAuth consent screen (External, publish)",
                f"Add authorized redirect URI: {redirect_uri}",
            ],
        ),
        (
            "Telegram Bot Setup",
            [
                "Open Telegram and message your bot to start a conversation",
                "The bot will use the chat ID you provided during setup",
                "Ensure the bot has permission to send messages in the target chat",
            ],
        ),
    ]

    if sns_sandbox:
        steps.append((
            "SNS SMS Sandbox Exit",
            [
                "Go to AWS Console > SNS > Text messaging (SMS)",
                "Request production access to send SMS to unverified numbers",
                f"Until approved, verify {data['owner_mobile']} as a sandbox destination",
            ],
        ))

    for i, (title, items) in enumerate(steps, 1):
        print(f"  {BOLD}{i}. {title}{RESET}")
        for item in items:
            print(f"     {item}")
        print()


# ---------------------------------------------------------------------------
# Optional cdk synth
# ---------------------------------------------------------------------------
def offer_cdk_synth() -> None:
    subheading("Final Validation")
    if confirm("Run 'cdk synth' to validate the stack?"):
        print()
        print(f"  Running {BOLD}cdk synth{RESET}...")
        result = subprocess.run(
            ["cdk", "synth"],
            cwd=str(ROOT),
            capture_output=False,
            check=False,
        )
        if result.returncode == 0:
            ok("cdk synth completed successfully.")
        else:
            fail(f"cdk synth exited with code {result.returncode}.")
            warn("Fix the errors above before running cdk deploy.")
    else:
        print()
        warn("Skipped cdk synth. Run it manually before deploying:")
        print(f"    cd {ROOT} && cdk synth")


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
def main() -> None:
    heading("OpenDeclawed Setup")
    print("  This script prepares your environment for CDK deployment.")
    print("  It will check prerequisites, collect configuration, and")
    print("  store secrets in AWS Secrets Manager.\n")

    # boto3 import (must be available)
    try:
        import boto3  # noqa: F811
    except ImportError:
        abort(
            "boto3 is not installed. Install it with:\n"
            "    uv pip install boto3"
        )

    session = boto3.Session(region_name=REQUIRED_REGION)

    # --- Preflight ---
    context = run_all_preflight(session)

    # --- Collect ---
    data = collect_data(session)

    # --- Store ---
    heading("Post-Collection")
    update_cdk_json(data)
    store_all_secrets(session, data)

    # --- Manual steps ---
    print_manual_steps(context["sns_sandbox"], data)

    # --- Optional synth ---
    offer_cdk_synth()

    heading("Setup Complete")
    print(f"  Next step: {BOLD}cdk deploy{RESET}")
    print(f"  Or with approval: {BOLD}cdk deploy --require-approval never{RESET}\n")


if __name__ == "__main__":
    main()
