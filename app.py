#!/usr/bin/env python3
import aws_cdk as cdk
from stacks.foundation_stack import FoundationStack
from stacks.security_stack import SecurityStack
from stacks.auth_stack import AuthStack
from stacks.compute_stack import ComputeStack
from stacks.secrets_stack import SecretsStack
from stacks.compliance_stack import ComplianceStack
from stacks.backup_stack import BackupStack


def require_context(app: cdk.App, key: str) -> str:
    """Return a required CDK context value or raise a clear error."""
    value = app.node.try_get_context(key)
    if value is None:
        raise ValueError(
            f"Required CDK context value '{key}' is missing. "
            f"Set it in cdk.json or via -c {key}=<value>"
        )
    return value


app = cdk.App()

# Validate all required context keys upfront
for key in [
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
]:
    require_context(app, key)

env = cdk.Environment(
    account=app.node.try_get_context("account_id"),
    region="ap-southeast-2",
)

# App-level tags inherited by all stacks
cdk.Tags.of(app).add("Project", "OpenDeclawed")
cdk.Tags.of(app).add("Environment", "production")
cdk.Tags.of(app).add("ManagedBy", "CDK")
cdk.Tags.of(app).add("CostCenter", "OpenDeclawed")

foundation = FoundationStack(app, "OpenDeclawed-Foundation", env=env)

security = SecurityStack(
    app, "OpenDeclawed-Security",
    vpc=foundation.vpc,
    log_bucket=foundation.log_bucket,
    env=env,
)

compute = ComputeStack(
    app, "OpenDeclawed-Compute",
    vpc=foundation.vpc,
    ec2_sg=security.ec2_sg,
    instance_role=security.instance_role,
    sns_topic=security.sns_topic,
    env=env,
)

auth = AuthStack(
    app, "OpenDeclawed-Auth",
    vpc=foundation.vpc,
    alb_sg=security.alb_sg,
    hosted_zone=foundation.hosted_zone,
    target_group=compute.target_group,
    log_bucket=foundation.log_bucket,
    env=env,
)

secrets = SecretsStack(
    app, "OpenDeclawed-Secrets",
    instance_role=security.instance_role,
    env=env,
)

compliance = ComplianceStack(
    app, "OpenDeclawed-Compliance",
    sns_topic=security.sns_topic,
    env=env,
)

backup = BackupStack(
    app, "OpenDeclawed-Backup",
    instance=compute.instance,
    sns_topic=security.sns_topic,
    env=env,
)

# Explicit dependencies
security.add_dependency(foundation)
compute.add_dependency(security)
auth.add_dependency(compute)
secrets.add_dependency(compute)
compliance.add_dependency(security)
backup.add_dependency(compute)

app.synth()
