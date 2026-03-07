"""Secret Rotation Lambda -- validates Gmail IMAP and CalDAV credentials.

This is a "validation rotation" Lambda. Because IMAP and CalDAV passwords are
managed by external services (Apple/Google), the Lambda cannot generate new
passwords. Instead it:

  1. Tests that the CURRENT credentials are still valid.
  2. If valid, marks rotation successful (promotes staging labels).
  3. If invalid, publishes an SNS alert requesting manual credential update.

Handler: handler
Environment variables: SNS_TOPIC_ARN
"""

import imaplib
import json
import logging
import os
import ssl
from urllib.request import Request, urlopen
from urllib.error import URLError

import boto3

logger = logging.getLogger()
logger.setLevel(logging.INFO)

SNS_TOPIC_ARN = os.environ.get("SNS_TOPIC_ARN", "")


def handler(event, context):
    """Secrets Manager rotation handler implementing the four-step protocol."""
    arn = event["SecretId"]
    token = event["ClientRequestToken"]
    step = event["Step"]

    client = boto3.client("secretsmanager")

    # Validate that the secret version exists and has the right staging label.
    metadata = client.describe_secret(SecretId=arn)
    if not metadata.get("RotationEnabled"):
        raise ValueError(f"Secret {arn} does not have rotation enabled.")

    versions = metadata.get("VersionIdsToStages", {})
    if token not in versions:
        raise ValueError(
            f"Secret version {token} has no stage for rotation of secret {arn}."
        )

    if "AWSCURRENT" in versions[token]:
        logger.info(
            "Secret version %s already set as AWSCURRENT for secret %s.", token, arn
        )
        return

    if "AWSPENDING" not in versions[token]:
        raise ValueError(
            f"Secret version {token} not set as AWSPENDING for rotation of secret {arn}."
        )

    dispatch = {
        "createSecret": _create_secret,
        "setSecret": _set_secret,
        "testSecret": _test_secret,
        "finishSecret": _finish_secret,
    }

    if step not in dispatch:
        raise ValueError(f"Invalid step parameter: {step}")

    dispatch[step](client, arn, token)


# ---------------------------------------------------------------------------
# Step 1: createSecret
# ---------------------------------------------------------------------------
def _create_secret(client, arn, token):
    """Ensure a pending secret version exists.

    For external credentials we cannot auto-generate passwords, so we copy the
    current secret value into the AWSPENDING stage. The testSecret step will
    validate that these credentials still work.
    """
    try:
        client.get_secret_value(SecretId=arn, VersionId=token, VersionStage="AWSPENDING")
        logger.info("createSecret: AWSPENDING version already exists for %s.", arn)
    except client.exceptions.ResourceNotFoundException:
        # Copy current secret value into AWSPENDING
        current = client.get_secret_value(SecretId=arn, VersionStage="AWSCURRENT")
        client.put_secret_value(
            SecretId=arn,
            ClientRequestToken=token,
            SecretString=current["SecretString"],
            VersionStages=["AWSPENDING"],
        )
        logger.info("createSecret: copied AWSCURRENT to AWSPENDING for %s.", arn)


# ---------------------------------------------------------------------------
# Step 2: setSecret
# ---------------------------------------------------------------------------
def _set_secret(client, arn, token):
    """No-op for external credentials -- password changes are managed externally."""
    logger.info("setSecret: no-op for external credential %s.", arn)


# ---------------------------------------------------------------------------
# Step 3: testSecret
# ---------------------------------------------------------------------------
def _test_secret(client, arn, token):
    """Test that the pending credentials are still valid.

    Determines the credential type from the secret JSON and runs the
    appropriate connectivity test. Sends an SNS alert if credentials are
    invalid.
    """
    pending = client.get_secret_value(
        SecretId=arn, VersionId=token, VersionStage="AWSPENDING"
    )
    secret = json.loads(pending["SecretString"])
    credential_type = secret.get("type", "").lower()

    try:
        if credential_type == "imap":
            _test_imap(secret)
        elif credential_type == "caldav":
            _test_caldav(secret)
        else:
            raise ValueError(
                f"Unknown credential type '{credential_type}' in secret {arn}."
            )
        logger.info("testSecret: credentials validated for %s.", arn)
    except Exception as exc:
        logger.error("testSecret: credential validation FAILED for %s: %s", arn, exc)
        _send_alert(arn, str(exc))
        raise


def _test_imap(secret):
    """Test IMAP credentials by connecting to the mail server."""
    host = secret.get("host", "imap.gmail.com")
    port = int(secret.get("port", 993))
    username = secret["username"]
    password = secret["password"]

    ctx = ssl.create_default_context()
    conn = imaplib.IMAP4_SSL(host=host, port=port, ssl_context=ctx)
    try:
        status, _ = conn.login(username, password)
        if status != "OK":
            raise RuntimeError(f"IMAP login returned status: {status}")
        logger.info("IMAP login successful for %s@%s:%d", username, host, port)
    finally:
        try:
            conn.logout()
        except Exception:
            pass


def _test_caldav(secret):
    """Test CalDAV credentials with a PROPFIND request to iCloud."""
    url = secret.get("url", "https://caldav.icloud.com")
    username = secret["username"]
    password = secret["password"]

    # Build a minimal PROPFIND request
    body = (
        '<?xml version="1.0" encoding="utf-8"?>'
        '<d:propfind xmlns:d="DAV:">'
        "<d:prop><d:current-user-principal/></d:prop>"
        "</d:propfind>"
    )

    # Use stdlib to avoid external dependency on requests
    import base64

    credentials = base64.b64encode(f"{username}:{password}".encode()).decode()

    req = Request(
        url,
        data=body.encode("utf-8"),
        method="PROPFIND",
        headers={
            "Content-Type": "application/xml; charset=utf-8",
            "Depth": "0",
            "Authorization": f"Basic {credentials}",
        },
    )

    try:
        response = urlopen(req, timeout=10)  # noqa: S310
        status_code = response.getcode()
        # CalDAV PROPFIND returns 207 Multi-Status on success
        if status_code not in (200, 207):
            raise RuntimeError(f"CalDAV PROPFIND returned HTTP {status_code}")
        logger.info("CalDAV PROPFIND successful for %s at %s", username, url)
    except URLError as exc:
        raise RuntimeError(f"CalDAV connection failed: {exc}") from exc


# ---------------------------------------------------------------------------
# Step 4: finishSecret
# ---------------------------------------------------------------------------
def _finish_secret(client, arn, token):
    """Promote AWSPENDING to AWSCURRENT, demote the old version."""
    metadata = client.describe_secret(SecretId=arn)
    versions = metadata.get("VersionIdsToStages", {})

    # Find the current version
    current_version = None
    for version_id, stages in versions.items():
        if "AWSCURRENT" in stages and version_id != token:
            current_version = version_id
            break

    # Promote AWSPENDING -> AWSCURRENT
    client.update_secret_version_stage(
        SecretId=arn,
        VersionStage="AWSCURRENT",
        MoveToVersionId=token,
        RemoveFromVersionId=current_version,
    )
    logger.info(
        "finishSecret: successfully promoted version %s to AWSCURRENT for %s.",
        token,
        arn,
    )


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
def _send_alert(secret_arn, error_message):
    """Publish an SNS alert that credentials need manual update."""
    if not SNS_TOPIC_ARN:
        logger.warning("SNS_TOPIC_ARN not set -- skipping alert.")
        return

    sns_client = boto3.client("sns")
    sns_client.publish(
        TopicArn=SNS_TOPIC_ARN,
        Subject="OpenDeclawed: Credential Rotation Failed -- Manual Update Required",
        Message=(
            f"Credential validation failed during secret rotation.\n\n"
            f"Secret ARN: {secret_arn}\n"
            f"Error: {error_message}\n\n"
            f"Action required: Update the credentials in AWS Secrets Manager "
            f"with valid external service credentials."
        ),
    )
    logger.info("SNS alert sent for failed credential rotation of %s.", secret_arn)
