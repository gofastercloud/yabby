#!/usr/bin/env python3
"""
OpenDeclawed safe ordered stack destruction.

Exports a final config snapshot before destroying all CDK stacks in
dependency-safe order.  By default, preserves the S3 log bucket and
Secrets Manager entries (RemovalPolicy.RETAIN).  Use --full to also
delete those retained resources.

Requirements: Python 3.11+, boto3 (install via uv).
Usage:        uv run teardown.py [--full]
"""

import argparse
import json
import signal
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

# ---------------------------------------------------------------------------
# ANSI helpers (same style as setup.py)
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
_cancelled = False


def _sigint_handler(_sig, _frame):
    global _cancelled
    _cancelled = True
    print(f"\n\n{YELLOW}Teardown interrupted by user.{RESET}")
    print(f"{YELLOW}Some stacks may have been partially destroyed.{RESET}")
    print(f"{YELLOW}Re-run teardown.py to resume cleanup.{RESET}")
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

# Destruction order: leaf stacks first, foundation last.
STACK_DESTRUCTION_ORDER = [
    "OpenDeclawed-Backup",
    "OpenDeclawed-Compliance",
    "OpenDeclawed-Secrets",
    "OpenDeclawed-Compute",
    "OpenDeclawed-Auth",
    "OpenDeclawed-Security",
    "OpenDeclawed-Foundation",
]

# All /openclaw/* secret paths managed by setup.py
SECRETS_PATHS = [
    "/openclaw/owner/email",
    "/openclaw/owner/mobile",
    "/openclaw/cognito/google-client-secret",
    "/openclaw/slack/bot-token",
    "/openclaw/gmail/imap-password",
    "/openclaw/caldav/credentials",
    "/openclaw/gdrive/oauth-token",
    "/openclaw/telegram/bot-token",
]


# ---------------------------------------------------------------------------
# Snapshot helpers
# ---------------------------------------------------------------------------
def collect_secret_arns(sm_client) -> list[dict]:
    """List all /openclaw/* secrets, returning ARN + name (never values)."""
    arns = []
    for path in SECRETS_PATHS:
        try:
            resp = sm_client.describe_secret(SecretId=path)
            arns.append({
                "name": resp["Name"],
                "arn": resp["ARN"],
                "created": resp.get("CreatedDate", "").isoformat()
                if hasattr(resp.get("CreatedDate", ""), "isoformat")
                else str(resp.get("CreatedDate", "")),
            })
        except sm_client.exceptions.ResourceNotFoundException:
            arns.append({"name": path, "arn": None, "status": "not_found"})
        except Exception as exc:
            arns.append({"name": path, "arn": None, "error": str(exc)})
    return arns


def load_cdk_context() -> dict:
    """Read cdk.json context block."""
    if CDK_JSON_PATH.exists():
        with open(CDK_JSON_PATH) as f:
            cdk = json.load(f)
        return cdk.get("context", {})
    return {}


def build_manifest(sm_client, account_id: str) -> dict:
    """Build the teardown manifest (no secret values, only ARNs + metadata)."""
    timestamp = datetime.now(timezone.utc).isoformat()
    return {
        "teardown_timestamp": timestamp,
        "account_id": account_id,
        "region": REQUIRED_REGION,
        "stacks_to_destroy": STACK_DESTRUCTION_ORDER,
        "secrets_manager_arns": collect_secret_arns(sm_client),
        "cdk_context": load_cdk_context(),
    }


def upload_manifest(s3_client, manifest: dict, log_bucket_name: str) -> str:
    """Upload manifest JSON to the S3 log bucket. Returns the S3 URI."""
    timestamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    key = f"teardown-snapshots/{timestamp}/manifest.json"
    body = json.dumps(manifest, indent=2, default=str)

    try:
        s3_client.put_object(
            Bucket=log_bucket_name,
            Key=key,
            Body=body.encode("utf-8"),
            ContentType="application/json",
        )
        s3_uri = f"s3://{log_bucket_name}/{key}"
        ok(f"Manifest uploaded: {s3_uri}")
        return s3_uri
    except Exception as exc:
        warn(f"Could not upload manifest to S3: {exc}")
        # Fall back to local save
        local_path = ROOT / "teardown-manifest.json"
        with open(local_path, "w") as f:
            f.write(body + "\n")
        warn(f"Saved manifest locally: {local_path}")
        return str(local_path)


# ---------------------------------------------------------------------------
# Stack destruction
# ---------------------------------------------------------------------------
def destroy_stack(stack_name: str) -> bool:
    """Run cdk destroy for a single stack. Returns True on success."""
    print(f"  Destroying {BOLD}{stack_name}{RESET}...", end=" ", flush=True)
    result = subprocess.run(
        ["cdk", "destroy", stack_name, "--force"],
        cwd=str(ROOT),
        capture_output=True,
        text=True,
    )
    if result.returncode == 0:
        print(f"{GREEN}done{RESET}")
        return True
    else:
        print(f"{RED}FAILED{RESET}")
        fail(f"  cdk destroy exit code: {result.returncode}")
        if result.stderr:
            for line in result.stderr.strip().splitlines()[-5:]:
                print(f"    {RED}{line}{RESET}")
        return False


# ---------------------------------------------------------------------------
# Full cleanup (--full flag)
# ---------------------------------------------------------------------------
def delete_secrets(sm_client) -> int:
    """Delete all /openclaw/* Secrets Manager entries. Returns count deleted."""
    subheading("Deleting Secrets Manager Entries")
    deleted = 0
    for path in SECRETS_PATHS:
        try:
            sm_client.delete_secret(
                SecretId=path,
                ForceDeleteWithoutRecovery=True,
            )
            ok(f"Deleted: {path}")
            deleted += 1
        except sm_client.exceptions.ResourceNotFoundException:
            warn(f"Not found (already deleted): {path}")
        except Exception as exc:
            fail(f"Could not delete {path}: {exc}")
    return deleted


def empty_and_delete_bucket(s3_client, s3_resource, log_bucket_name: str) -> bool:
    """Empty and delete the S3 log bucket. Returns True on success."""
    subheading("Deleting S3 Log Bucket")
    print(f"  Emptying bucket {BOLD}{log_bucket_name}{RESET}...")

    try:
        bucket = s3_resource.Bucket(log_bucket_name)
        # Delete all object versions (handles versioned buckets)
        try:
            versions = bucket.object_versions.all()
            version_count = 0
            batch = []
            for v in versions:
                batch.append({"Key": v.object_key, "VersionId": v.id})
                version_count += 1
                if len(batch) >= 1000:
                    bucket.delete_objects(Delete={"Objects": batch})
                    batch = []
            if batch:
                bucket.delete_objects(Delete={"Objects": batch})
            if version_count > 0:
                ok(f"Deleted {version_count} object versions")
        except Exception:
            # Bucket may not be versioned; delete objects normally
            obj_count = 0
            batch = []
            for obj in bucket.objects.all():
                batch.append({"Key": obj.key})
                obj_count += 1
                if len(batch) >= 1000:
                    bucket.delete_objects(Delete={"Objects": batch})
                    batch = []
            if batch:
                bucket.delete_objects(Delete={"Objects": batch})
            if obj_count > 0:
                ok(f"Deleted {obj_count} objects")

        # Delete the bucket itself
        s3_client.delete_bucket(Bucket=log_bucket_name)
        ok(f"Deleted bucket: {log_bucket_name}")
        return True

    except s3_client.exceptions.NoSuchBucket:
        warn(f"Bucket {log_bucket_name} does not exist (already deleted)")
        return True
    except Exception as exc:
        fail(f"Could not delete bucket: {exc}")
        return False


# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
def print_summary(
    destroyed: list[str],
    failed: list[str],
    full: bool,
    secrets_deleted: int,
    bucket_deleted: bool,
    log_bucket_name: str,
) -> None:
    heading("Teardown Summary")

    if destroyed:
        subheading("Destroyed Stacks")
        for name in destroyed:
            ok(name)

    if failed:
        subheading("Failed Stacks")
        for name in failed:
            fail(name)

    subheading("Retained Resources" if not full else "Cleanup Results")

    if full:
        if secrets_deleted > 0:
            ok(f"Secrets Manager: {secrets_deleted} entries deleted")
        else:
            warn("Secrets Manager: no entries were deleted")
        if bucket_deleted:
            ok(f"S3 bucket {log_bucket_name}: deleted")
        else:
            fail(f"S3 bucket {log_bucket_name}: could not be deleted")
    else:
        warn(
            f"S3 log bucket {BOLD}{log_bucket_name}{RESET} "
            f"{YELLOW}preserved{RESET} (RemovalPolicy.RETAIN)"
        )
        warn(
            f"Secrets Manager entries {BOLD}/openclaw/*{RESET} "
            f"{YELLOW}preserved{RESET} (RemovalPolicy.RETAIN)"
        )
        print(
            f"\n  {CYAN}To remove retained resources, re-run with "
            f"{BOLD}--full{RESET}"
        )

    if failed:
        print(
            f"\n  {RED}Some stacks failed to destroy. "
            f"Check CloudFormation in the AWS Console.{RESET}"
        )


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
def main() -> None:
    parser = argparse.ArgumentParser(
        description="OpenDeclawed safe ordered stack teardown.",
    )
    parser.add_argument(
        "--full",
        action="store_true",
        help="Also delete retained S3 log bucket and Secrets Manager entries.",
    )
    args = parser.parse_args()

    heading("OpenDeclawed Teardown")

    # --- boto3 ---
    try:
        import boto3
    except ImportError:
        abort(
            "boto3 is not installed. Install it with:\n"
            "    uv pip install boto3"
        )

    # --- Resolve account ID and bucket name ---
    account_id = _get_account_id()
    log_bucket_name = f"{LOG_BUCKET_PREFIX}-{account_id}"

    # --- Confirmation ---
    print(
        f"  {RED}{BOLD}WARNING:{RESET} This will destroy ALL OpenDeclawed "
        f"CDK stacks in account {account_id}."
    )
    if args.full:
        print(
            f"  {RED}{BOLD}--full mode:{RESET} S3 log bucket and Secrets "
            f"Manager entries will ALSO be deleted."
        )
    print()
    print(f"  Stacks to destroy (in order):")
    for name in STACK_DESTRUCTION_ORDER:
        print(f"    - {name}")
    print()

    answer = input(
        f"  {BOLD}Type 'DESTROY' to confirm:{RESET} "
    ).strip()
    if answer != "DESTROY":
        print(f"\n{YELLOW}Teardown cancelled.{RESET}")
        sys.exit(0)

    session = boto3.Session(region_name=REQUIRED_REGION)
    sm_client = session.client("secretsmanager")
    s3_client = session.client("s3")

    # --- Export snapshot ---
    heading("Exporting Config Snapshot")
    manifest = build_manifest(sm_client, account_id)
    upload_manifest(s3_client, manifest, log_bucket_name)

    # --- Destroy stacks ---
    heading("Destroying Stacks")
    destroyed = []
    failed = []

    for stack_name in STACK_DESTRUCTION_ORDER:
        if _cancelled:
            break
        if destroy_stack(stack_name):
            destroyed.append(stack_name)
        else:
            failed.append(stack_name)
            warn(
                f"Continuing with remaining stacks despite failure "
                f"on {stack_name}..."
            )

    # --- Full cleanup ---
    secrets_deleted = 0
    bucket_deleted = False

    if args.full and not _cancelled:
        heading("Full Cleanup")
        secrets_deleted = delete_secrets(sm_client)

        s3_resource = session.resource("s3")
        bucket_deleted = empty_and_delete_bucket(s3_client, s3_resource, log_bucket_name)

    # --- Summary ---
    print_summary(destroyed, failed, args.full, secrets_deleted, bucket_deleted, log_bucket_name)


if __name__ == "__main__":
    main()
