#!/usr/bin/env python3
"""
OpenDeclawed restore from existing state.

Discovers existing Secrets Manager entries and S3 teardown snapshots,
validates credentials, and rebuilds CDK stacks from recovered or
newly-provided configuration.

Requirements: Python 3.11+, boto3 (install via uv).
Usage:        uv run restore.py [--skip-validation]
"""

import argparse
import base64
import getpass
import imaplib
import json
import re
import signal
import ssl
import subprocess
import sys
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

# ---------------------------------------------------------------------------
# ANSI helpers (same style as setup.py / teardown.py)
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
    print(f"\n\n{YELLOW}Restore cancelled by user.{RESET}")
    sys.exit(130)


signal.signal(signal.SIGINT, _sigint_handler)

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------
ROOT = Path(__file__).resolve().parent
CDK_JSON_PATH = ROOT / "cdk.json"

REQUIRED_REGION = "ap-southeast-2"
LOG_BUCKET_PREFIX = "openclaw-logs"


def _get_account_id() -> str:
    """Read account ID from cdk.json context."""
    if CDK_JSON_PATH.exists():
        with open(CDK_JSON_PATH) as f:
            ctx = json.load(f).get("context", {})
            if ctx.get("account_id"):
                return ctx["account_id"]
    raise RuntimeError(
        "Cannot determine account ID. Ensure cdk.json exists with context.account_id."
    )

# Secrets that setup.py creates, keyed by their SM path.
# The value is a human-readable label used in prompts.
SECRETS_INFO = {
    "/openclaw/owner/email": {
        "label": "Owner email",
        "validator": "email",
        "secret_input": False,
    },
    "/openclaw/owner/mobile": {
        "label": "Owner mobile (E.164)",
        "validator": "e164",
        "secret_input": False,
    },
    "/openclaw/cognito/google-client-secret": {
        "label": "Google OAuth Client Secret",
        "validator": "nonempty",
        "secret_input": True,
    },
    "/openclaw/slack/bot-token": {
        "label": "Slack bot token (xoxb-...)",
        "validator": "xoxb",
        "secret_input": True,
    },
    "/openclaw/gmail/imap-password": {
        "label": "Gmail app-specific password",
        "validator": "nonempty",
        "secret_input": True,
    },
    "/openclaw/caldav/credentials": {
        "label": "iCloud CalDAV credentials (JSON)",
        "validator": "json",
        "secret_input": True,
    },
    "/openclaw/gdrive/oauth-token": {
        "label": "Google Drive OAuth token (JSON)",
        "validator": "json",
        "secret_input": True,
    },
    "/openclaw/telegram/bot-token": {
        "label": "Telegram bot token (from @BotFather)",
        "validator": "nonempty",
        "secret_input": True,
    },
}


# ---------------------------------------------------------------------------
# Validators (mirrored from setup.py)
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


VALIDATORS = {
    "email": (validate_email, "Invalid email format."),
    "e164": (validate_e164, "Must start with + followed by 7-15 digits."),
    "nonempty": (validate_nonempty, "Value cannot be empty."),
    "xoxb": (validate_xoxb, "Must start with xoxb-"),
    "json": (validate_json, "Must be valid JSON."),
}


# ---------------------------------------------------------------------------
# Prompt helper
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


# ---------------------------------------------------------------------------
# Connection testers (mirrored from setup.py)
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
# Discovery: Secrets Manager
# ---------------------------------------------------------------------------
def discover_secrets(sm_client) -> dict[str, dict]:
    """
    Check which /openclaw/* secrets exist in Secrets Manager.
    Returns dict keyed by secret path with status + value.
    """
    results = {}
    for path, info in SECRETS_INFO.items():
        try:
            resp = sm_client.get_secret_value(SecretId=path)
            results[path] = {
                "status": "found",
                "value": resp["SecretString"],
                "arn": resp["ARN"],
                "label": info["label"],
            }
            ok(f"Found: {path}")
        except sm_client.exceptions.ResourceNotFoundException:
            results[path] = {
                "status": "missing",
                "value": None,
                "arn": None,
                "label": info["label"],
            }
            warn(f"Missing: {path}")
        except Exception as exc:
            results[path] = {
                "status": "error",
                "value": None,
                "arn": None,
                "label": info["label"],
                "error": str(exc),
            }
            fail(f"Error reading {path}: {exc}")

    return results


# ---------------------------------------------------------------------------
# Discovery: S3 teardown snapshots
# ---------------------------------------------------------------------------
def discover_snapshots(s3_client, log_bucket_name: str) -> list[dict]:
    """List available teardown snapshots in S3. Returns list sorted newest first."""
    snapshots = []
    try:
        paginator = s3_client.get_paginator("list_objects_v2")
        for page in paginator.paginate(
            Bucket=log_bucket_name,
            Prefix="teardown-snapshots/",
        ):
            for obj in page.get("Contents", []):
                key = obj["Key"]
                if key.endswith("/manifest.json"):
                    snapshots.append({
                        "key": key,
                        "last_modified": obj["LastModified"],
                        "size": obj["Size"],
                    })
    except s3_client.exceptions.NoSuchBucket:
        warn(f"S3 bucket {log_bucket_name} does not exist")
        return []
    except Exception as exc:
        warn(f"Could not list S3 snapshots: {exc}")
        return []

    # Sort newest first
    snapshots.sort(key=lambda s: s["last_modified"], reverse=True)
    return snapshots


def load_snapshot(s3_client, key: str, log_bucket_name: str) -> dict | None:
    """Download and parse a snapshot manifest from S3."""
    try:
        resp = s3_client.get_object(Bucket=log_bucket_name, Key=key)
        body = resp["Body"].read().decode("utf-8")
        return json.loads(body)
    except Exception as exc:
        fail(f"Could not load snapshot: {exc}")
        return None


# ---------------------------------------------------------------------------
# Credential validation
# ---------------------------------------------------------------------------
def validate_credentials(secrets: dict[str, dict]) -> dict[str, bool]:
    """
    Test existing credentials for Gmail, CalDAV, and Slack.
    Returns dict mapping secret path to validity boolean.
    """
    results = {}

    # --- Gmail IMAP ---
    email_entry = secrets.get("/openclaw/owner/email", {})
    imap_entry = secrets.get("/openclaw/gmail/imap-password", {})
    if (
        email_entry.get("status") == "found"
        and imap_entry.get("status") == "found"
    ):
        subheading("Gmail IMAP Validation")
        valid = test_imap(email_entry["value"], imap_entry["value"])
        results["/openclaw/gmail/imap-password"] = valid
    else:
        results["/openclaw/gmail/imap-password"] = False

    # --- CalDAV ---
    caldav_entry = secrets.get("/openclaw/caldav/credentials", {})
    if caldav_entry.get("status") == "found":
        subheading("CalDAV Validation")
        try:
            creds = json.loads(caldav_entry["value"])
            valid = test_caldav(creds["username"], creds["password"])
            results["/openclaw/caldav/credentials"] = valid
        except (json.JSONDecodeError, KeyError):
            fail("CalDAV credentials malformed")
            results["/openclaw/caldav/credentials"] = False
    else:
        results["/openclaw/caldav/credentials"] = False

    # --- Slack ---
    slack_entry = secrets.get("/openclaw/slack/bot-token", {})
    if slack_entry.get("status") == "found":
        subheading("Slack Token Validation")
        valid = test_slack_token(slack_entry["value"])
        results["/openclaw/slack/bot-token"] = valid
    else:
        results["/openclaw/slack/bot-token"] = False

    return results


# ---------------------------------------------------------------------------
# Collect missing / expired credentials
# ---------------------------------------------------------------------------
def prompt_for_secret(path: str) -> str:
    """Prompt the user for a single secret value based on its path."""
    info = SECRETS_INFO[path]
    validator_name = info["validator"]
    validator_fn, error_msg = VALIDATORS[validator_name]

    return prompt(
        info["label"],
        secret=info["secret_input"],
        validator=validator_fn,
        error_msg=error_msg,
    )


def collect_missing_secrets(
    sm_client,
    secrets: dict[str, dict],
    validation_results: dict[str, bool],
) -> dict[str, dict]:
    """
    For secrets that are missing or have expired credentials,
    prompt the user for new values and store them.
    Returns updated secrets dict.
    """
    needs_input = []

    for path in SECRETS_INFO:
        entry = secrets.get(path, {})
        if entry.get("status") != "found":
            needs_input.append((path, "missing"))
        elif path in validation_results and not validation_results[path]:
            needs_input.append((path, "expired"))

    if not needs_input:
        ok("All credentials present and valid. Nothing to collect.")
        return secrets

    subheading("Collecting Missing / Expired Credentials")
    for path, reason in needs_input:
        reason_label = (
            f"{RED}expired{RESET}" if reason == "expired"
            else f"{YELLOW}missing{RESET}"
        )
        print(f"\n  {BOLD}{path}{RESET} ({reason_label})")

        new_value = prompt_for_secret(path)

        # Store in Secrets Manager
        try:
            try:
                sm_client.describe_secret(SecretId=path)
                sm_client.update_secret(SecretId=path, SecretString=new_value)
                ok(f"Updated: {path}")
            except sm_client.exceptions.ResourceNotFoundException:
                sm_client.create_secret(
                    Name=path,
                    SecretString=new_value,
                    Description=f"OpenDeclawed: {SECRETS_INFO[path]['label']}",
                )
                ok(f"Created: {path}")
        except Exception as exc:
            fail(f"Could not store {path}: {exc}")

        secrets[path] = {
            "status": "found",
            "value": new_value,
            "arn": secrets.get(path, {}).get("arn"),
            "label": SECRETS_INFO[path]["label"],
        }

    return secrets


# ---------------------------------------------------------------------------
# cdk.json context merge
# ---------------------------------------------------------------------------
def merge_cdk_context(secrets: dict[str, dict], snapshot_context: dict | None) -> None:
    """Merge restored values into cdk.json context."""
    subheading("Updating cdk.json Context")

    if CDK_JSON_PATH.exists():
        with open(CDK_JSON_PATH) as f:
            cdk = json.load(f)
    else:
        cdk = {"app": "python3 app.py", "context": {}}

    ctx = cdk.setdefault("context", {})

    # If we have a snapshot, restore its context first
    if snapshot_context:
        for key, value in snapshot_context.items():
            if key not in ctx:
                ctx[key] = value
                ok(f"Restored from snapshot: {key}")

    # Derive context values from secrets where possible
    email_entry = secrets.get("/openclaw/owner/email", {})
    if email_entry.get("status") == "found" and email_entry.get("value"):
        ctx["owner_email"] = email_entry["value"]

    mobile_entry = secrets.get("/openclaw/owner/mobile", {})
    if mobile_entry.get("status") == "found" and mobile_entry.get("value"):
        ctx["owner_mobile"] = mobile_entry["value"]

    caldav_entry = secrets.get("/openclaw/caldav/credentials", {})
    if caldav_entry.get("status") == "found" and caldav_entry.get("value"):
        try:
            creds = json.loads(caldav_entry["value"])
            ctx["caldav_username"] = creds.get("username", "")
            ctx["caldav_server"] = creds.get(
                "server", "https://caldav.icloud.com"
            )
        except (json.JSONDecodeError, KeyError):
            pass

    with open(CDK_JSON_PATH, "w") as f:
        json.dump(cdk, f, indent=2)
        f.write("\n")

    ok(f"cdk.json updated: {CDK_JSON_PATH}")


# ---------------------------------------------------------------------------
# Validation report
# ---------------------------------------------------------------------------
def print_validation_report(
    secrets: dict[str, dict],
    validation_results: dict[str, bool],
) -> None:
    subheading("Credential Status")

    testable = {
        "/openclaw/gmail/imap-password": "Gmail IMAP",
        "/openclaw/caldav/credentials": "iCloud CalDAV",
        "/openclaw/slack/bot-token": "Slack Bot Token",
    }

    for path, label in testable.items():
        if path in validation_results:
            if validation_results[path]:
                ok(f"{label}: {GREEN}valid{RESET}")
            else:
                fail(f"{label}: {RED}expired / invalid{RESET}")
        else:
            warn(f"{label}: not tested")

    # Non-testable secrets: just report found/missing
    for path in SECRETS_INFO:
        if path not in testable:
            entry = secrets.get(path, {})
            if entry.get("status") == "found":
                ok(f"{entry.get('label', path)}: present")
            else:
                warn(f"{SECRETS_INFO[path]['label']}: missing")


# ---------------------------------------------------------------------------
# Deploy offer
# ---------------------------------------------------------------------------
def offer_cdk_deploy() -> None:
    subheading("Deploy")
    if confirm("Run 'cdk deploy --all' to rebuild all stacks?", default=False):
        print()
        print(f"  Running {BOLD}cdk deploy --all{RESET}...")
        result = subprocess.run(
            ["cdk", "deploy", "--all", "--require-approval", "never"],
            cwd=str(ROOT),
            capture_output=False,
            check=False,
        )
        if result.returncode == 0:
            ok("cdk deploy completed successfully.")
        else:
            fail(f"cdk deploy exited with code {result.returncode}.")
            warn("Check the errors above and fix before retrying.")
    else:
        print()
        warn("Skipped deployment. Run manually when ready:")
        print(f"    cd {ROOT} && cdk deploy --all")


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
def main() -> None:
    parser = argparse.ArgumentParser(
        description="OpenDeclawed restore from existing state.",
    )
    parser.add_argument(
        "--skip-validation",
        action="store_true",
        help="Skip credential validation tests (IMAP, CalDAV, Slack).",
    )
    args = parser.parse_args()

    heading("OpenDeclawed Restore")
    print("  This script discovers existing infrastructure state and")
    print("  rebuilds OpenDeclawed stacks from recovered configuration.\n")

    # --- boto3 ---
    try:
        import boto3
    except ImportError:
        abort(
            "boto3 is not installed. Install it with:\n"
            "    uv pip install boto3"
        )

    session = boto3.Session(region_name=REQUIRED_REGION)
    sm_client = session.client("secretsmanager")
    s3_client = session.client("s3")

    # --- Resolve account ID and bucket name ---
    account_id = _get_account_id()
    log_bucket_name = f"{LOG_BUCKET_PREFIX}-{account_id}"

    # --- Step 1: Discover existing secrets ---
    heading("Step 1: Discovering Existing Secrets")
    secrets = discover_secrets(sm_client)

    found_count = sum(1 for s in secrets.values() if s["status"] == "found")
    total_count = len(secrets)
    print(
        f"\n  Found {BOLD}{found_count}/{total_count}{RESET} secrets "
        f"in Secrets Manager."
    )

    # If nothing exists, suggest setup.py instead
    if found_count == 0:
        warn("No existing secrets found.")
        print(
            f"\n  {CYAN}No previous state detected. Consider running "
            f"{BOLD}uv run setup.py{RESET}{CYAN} for a fresh setup "
            f"instead.{RESET}"
        )
        if not confirm("Continue with restore anyway?", default=False):
            print(f"\n{YELLOW}Restore cancelled.{RESET}")
            sys.exit(0)

    # --- Step 2: Check for S3 teardown snapshots ---
    heading("Step 2: Checking for Teardown Snapshots")
    snapshot_context = None
    snapshots = discover_snapshots(s3_client, log_bucket_name)

    if snapshots:
        ok(f"Found {len(snapshots)} teardown snapshot(s)")
        latest = snapshots[0]
        ts = latest["last_modified"]
        ts_str = (
            ts.strftime("%Y-%m-%d %H:%M:%S UTC")
            if hasattr(ts, "strftime")
            else str(ts)
        )
        print(f"\n  Latest snapshot: {BOLD}{latest['key']}{RESET}")
        print(f"  Date: {ts_str}")

        if confirm("Restore from this snapshot?"):
            manifest = load_snapshot(s3_client, latest["key"], log_bucket_name)
            if manifest:
                ok("Snapshot loaded successfully")
                snapshot_context = manifest.get("cdk_context", {})

                # Show what will be restored
                if snapshot_context:
                    print(f"\n  Context keys to restore:")
                    for key in sorted(snapshot_context.keys()):
                        print(f"    - {key}")
                else:
                    warn("Snapshot contains no cdk.json context")

                # Show secrets ARN info from snapshot
                snapshot_secrets = manifest.get("secrets_manager_arns", [])
                if snapshot_secrets:
                    arn_count = sum(
                        1 for s in snapshot_secrets if s.get("arn")
                    )
                    print(
                        f"\n  Snapshot references {arn_count} secret ARN(s)"
                    )
            else:
                warn("Could not load snapshot, continuing without it")
    else:
        warn("No teardown snapshots found in S3")

    # --- Step 3: Validate existing credentials ---
    validation_results: dict[str, bool] = {}
    if not args.skip_validation:
        heading("Step 3: Validating Existing Credentials")
        validation_results = validate_credentials(secrets)
        print_validation_report(secrets, validation_results)
    else:
        heading("Step 3: Credential Validation (skipped)")
        warn("Skipped credential validation (--skip-validation)")

    # --- Step 4: Collect missing / expired ---
    heading("Step 4: Collecting Missing Credentials")
    secrets = collect_missing_secrets(sm_client, secrets, validation_results)

    # --- Step 5: Merge into cdk.json ---
    heading("Step 5: Merging Configuration")
    merge_cdk_context(secrets, snapshot_context)

    # --- Step 6: Offer deploy ---
    heading("Step 6: Rebuild")
    offer_cdk_deploy()

    heading("Restore Complete")
    print(
        f"  All credentials are in Secrets Manager and cdk.json is updated."
    )
    print(
        f"  If you skipped deployment, run: "
        f"{BOLD}cdk deploy --all{RESET}\n"
    )


if __name__ == "__main__":
    main()
