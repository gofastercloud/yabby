#!/usr/bin/env python3
import aws_cdk as cdk
from stacks.foundation_stack import FoundationStack
from stacks.security_stack import SecurityStack
from stacks.auth_stack import AuthStack
from stacks.compute_stack import ComputeStack
from stacks.secrets_stack import SecretsStack
from stacks.compliance_stack import ComplianceStack
from stacks.backup_stack import BackupStack

app = cdk.App()

env = cdk.Environment(
    account=app.node.try_get_context("account_id"),
    region="ap-southeast-2",
)

foundation = FoundationStack(app, "OpenDeclawed-Foundation", env=env)

security = SecurityStack(
    app, "OpenDeclawed-Security",
    vpc=foundation.vpc,
    log_bucket=foundation.log_bucket,
    env=env,
)

auth = AuthStack(
    app, "OpenDeclawed-Auth",
    vpc=foundation.vpc,
    alb_sg=security.alb_sg,
    hosted_zone=foundation.hosted_zone,
    env=env,
)

compute = ComputeStack(
    app, "OpenDeclawed-Compute",
    vpc=foundation.vpc,
    ec2_sg=security.ec2_sg,
    instance_role=security.instance_role,
    alb=auth.alb,
    target_group=auth.target_group,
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
auth.add_dependency(security)
compute.add_dependency(auth)
secrets.add_dependency(compute)
compliance.add_dependency(security)
backup.add_dependency(compute)

app.synth()
