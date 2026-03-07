"""Shared fixtures for OpenDeclawed CDK tests."""

import json
import os

import aws_cdk as cdk
import pytest

from stacks.foundation_stack import FoundationStack
from stacks.security_stack import SecurityStack
from stacks.compute_stack import ComputeStack
from stacks.auth_stack import AuthStack
from stacks.secrets_stack import SecretsStack
from stacks.compliance_stack import ComplianceStack
from stacks.backup_stack import BackupStack


TEST_CONTEXT = {
    "account_id": "123456789012",
    "region": "ap-southeast-2",
    "domain_fqdn": "claw.example.com",
    "hosted_zone_name": "claw.example.com",
    "bedrock_model_id": "anthropic.claude-sonnet-4-6",
    "instance_type": "t4g.small",
    "vpc_cidr": "10.0.0.0/16",
    "openclaw_port": 18789,
    "google_client_id": "test-google-client-id.apps.googleusercontent.com",
    "cognito_domain_prefix": "openclaw-test",
    "cloudwatch_retention_days": 90,
    "s3_transition_ia_days": 90,
    "s3_expiry_days": 365,
    "backup_daily_retention_days": 7,
    "backup_weekly_retention_weeks": 4,
    "secret_rotation_days": 90,
    "health_digest_cron": "cron(0 21 * * ? *)",
}

TEST_ENV = cdk.Environment(account="123456789012", region="ap-southeast-2")

SNAPSHOT_DIR = os.path.join(os.path.dirname(__file__), "snapshots")


@pytest.fixture
def app():
    """CDK App with all required test context values."""
    return cdk.App(context=TEST_CONTEXT)


@pytest.fixture
def foundation_stack(app):
    return FoundationStack(app, "TestFoundation", env=TEST_ENV)


@pytest.fixture
def security_stack(app, foundation_stack):
    return SecurityStack(
        app,
        "TestSecurity",
        vpc=foundation_stack.vpc,
        log_bucket=foundation_stack.log_bucket,
        env=TEST_ENV,
    )


@pytest.fixture
def compute_stack(app, foundation_stack, security_stack):
    return ComputeStack(
        app,
        "TestCompute",
        vpc=foundation_stack.vpc,
        ec2_sg=security_stack.ec2_sg,
        instance_role=security_stack.instance_role,
        sns_topic=security_stack.sns_topic,
        env=TEST_ENV,
    )


@pytest.fixture
def auth_stack(app, foundation_stack, security_stack, compute_stack):
    return AuthStack(
        app,
        "TestAuth",
        vpc=foundation_stack.vpc,
        alb_sg=security_stack.alb_sg,
        hosted_zone=foundation_stack.hosted_zone,
        target_group=compute_stack.target_group,
        log_bucket=foundation_stack.log_bucket,
        env=TEST_ENV,
    )


@pytest.fixture
def secrets_stack(app, security_stack):
    return SecretsStack(
        app,
        "TestSecrets",
        instance_role=security_stack.instance_role,
        env=TEST_ENV,
    )


@pytest.fixture
def compliance_stack(app, security_stack):
    return ComplianceStack(
        app,
        "TestCompliance",
        sns_topic=security_stack.sns_topic,
        env=TEST_ENV,
    )


@pytest.fixture
def backup_stack(app, compute_stack, security_stack):
    return BackupStack(
        app,
        "TestBackup",
        instance=compute_stack.instance,
        sns_topic=security_stack.sns_topic,
        env=TEST_ENV,
    )


def get_template(stack: cdk.Stack) -> dict:
    """Synthesize a stack and return its CloudFormation template as a dict."""
    return json.loads(json.dumps(
        cdk.assertions.Template.from_stack(stack).to_json()
    ))
