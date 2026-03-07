"""Tests for CDK context validation."""

import pytest
import aws_cdk as cdk

from tests.conftest import TEST_CONTEXT


def require_context(app: cdk.App, key: str) -> str:
    """Local copy of require_context from app.py for isolated testing."""
    value = app.node.try_get_context(key)
    if value is None:
        raise ValueError(
            f"Required CDK context value '{key}' is missing. "
            f"Set it in cdk.json or via -c {key}=<value>"
        )
    return value


REQUIRED_KEYS = [
    "account_id",
    "region",
    "domain_fqdn",
    "hosted_zone_name",
    "bedrock_model_id",
    "instance_type",
    "vpc_cidr",
    "openclaw_port",
    "google_client_id",
    "cognito_domain_prefix",
    "cloudwatch_retention_days",
    "s3_transition_ia_days",
    "s3_expiry_days",
    "backup_daily_retention_days",
    "backup_weekly_retention_weeks",
    "secret_rotation_days",
    "health_digest_cron",
]


class TestRequireContext:
    def test_require_context_returns_value(self):
        app = cdk.App(context={"test_key": "test_value"})
        assert require_context(app, "test_key") == "test_value"

    def test_require_context_raises_on_missing_key(self):
        app = cdk.App(context={})
        with pytest.raises(ValueError, match="Required CDK context value 'missing_key' is missing"):
            require_context(app, "missing_key")

    def test_error_message_includes_key_name(self):
        app = cdk.App(context={})
        with pytest.raises(ValueError, match="my_key"):
            require_context(app, "my_key")

    def test_all_required_keys_present_in_test_context(self):
        """All keys validated in app.py should be in TEST_CONTEXT."""
        for key in REQUIRED_KEYS:
            assert key in TEST_CONTEXT, f"TEST_CONTEXT missing required key: {key}"

    @pytest.mark.parametrize("missing_key", [
        "account_id",
        "domain_fqdn",
        "bedrock_model_id",
        "instance_type",
        "vpc_cidr",
        "openclaw_port",
    ])
    def test_missing_required_key_raises_valueerror(self, missing_key):
        partial_context = {k: v for k, v in TEST_CONTEXT.items() if k != missing_key}
        app = cdk.App(context=partial_context)
        with pytest.raises(ValueError, match=missing_key):
            require_context(app, missing_key)
