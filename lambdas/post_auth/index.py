"""Cognito post-authentication trigger.

Validates that the authenticating user's email matches the owner email
stored in AWS Secrets Manager.  Non-owners are rejected and an SNS alert
is published.

The owner email is cached for the lifetime of the Lambda execution
environment so that Secrets Manager is not called on every invocation.
"""

import json
import logging
import os
from datetime import datetime, timezone

import boto3

logger = logging.getLogger()
logger.setLevel(logging.INFO)

# ---------------------------------------------------------------------------
# Clients (created once per cold start)
# ---------------------------------------------------------------------------
_secrets_client = boto3.client("secretsmanager")
_sns_client = boto3.client("sns")

# ---------------------------------------------------------------------------
# Module-level cache for the owner email
# ---------------------------------------------------------------------------
_owner_email_cache: str | None = None


def _get_owner_email() -> str:
    """Return the owner email, fetching from Secrets Manager only on first call."""
    global _owner_email_cache
    if _owner_email_cache is not None:
        return _owner_email_cache

    secret_name = os.environ["OWNER_EMAIL_SECRET"]
    response = _secrets_client.get_secret_value(SecretId=secret_name)
    raw = response["SecretString"]

    # Support both plain-text and JSON-wrapped values
    try:
        parsed = json.loads(raw)
        if isinstance(parsed, dict):
            # Accept {"email": "..."} or first value in the dict
            _owner_email_cache = parsed.get("email", next(iter(parsed.values())))
        else:
            _owner_email_cache = str(parsed)
    except (json.JSONDecodeError, StopIteration):
        _owner_email_cache = raw.strip()

    return _owner_email_cache


def handler(event, context):
    """Cognito POST_AUTHENTICATION trigger handler.

    Allows the request only when the authenticated email matches the
    configured owner email.  All other attempts are logged, alerted,
    and rejected.
    """
    user_attributes = event.get("request", {}).get("userAttributes", {})
    login_email = user_attributes.get("email", "unknown")
    timestamp = datetime.now(timezone.utc).isoformat()

    owner_email = _get_owner_email()

    if login_email.lower() == owner_email.lower():
        logger.info(
            "Authorized login for owner: %s at %s",
            login_email,
            timestamp,
        )
        return event

    # --- Unauthorized attempt ---
    # Extract source IP if available from the Cognito trigger context
    source_ip = (
        event.get("request", {})
        .get("userAttributes", {})
        .get("custom:source_ip", "unavailable")
    )
    # callerContext may carry sourceIp in some trigger versions
    caller_context = event.get("callerContext", {})
    if source_ip == "unavailable":
        source_ip = caller_context.get("sourceIp", "unavailable")

    logger.warning(
        "UNAUTHORIZED login attempt: email=%s, timestamp=%s, source_ip=%s",
        login_email,
        timestamp,
        source_ip,
    )

    # Publish SNS alert
    sns_topic_arn = os.environ.get("SNS_TOPIC_ARN")
    if sns_topic_arn:
        try:
            _sns_client.publish(
                TopicArn=sns_topic_arn,
                Subject="OpenDeclawed: Unauthorized Login Attempt",
                Message=(
                    f"Unauthorized Cognito login attempt from {login_email}\n"
                    f"Timestamp: {timestamp}\n"
                    f"Source IP: {source_ip}\n"
                ),
            )
        except Exception:
            logger.exception("Failed to publish SNS alert")

    raise Exception(
        f"Unauthorized: {login_email} is not the registered owner"
    )
