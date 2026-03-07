"""ComplianceStack -- AWS Config managed rules and Security Hub with alerting.

Constructor takes:
    sns_topic  -- sns.Topic from SecurityStack

No exports.
"""

import aws_cdk as cdk
from aws_cdk import (
    Stack,
    aws_config as config,
    aws_events as events,
    aws_events_targets as targets,
    aws_iam as iam,
    aws_s3 as s3,
    aws_securityhub as securityhub,
    aws_sns as sns,
)
from constructs import Construct


class ComplianceStack(Stack):
    """AWS Config and Security Hub compliance controls for OpenDeclawed."""

    def __init__(
        self,
        scope: Construct,
        construct_id: str,
        *,
        sns_topic: sns.Topic,
        **kwargs,
    ) -> None:
        super().__init__(scope, construct_id, **kwargs)

        # -----------------------------------------------------------------
        # AWS Config -- IAM role for the configuration recorder
        # -----------------------------------------------------------------
        config_role = iam.Role(
            self,
            "ConfigRole",
            assumed_by=iam.ServicePrincipal("config.amazonaws.com"),
            managed_policies=[
                iam.ManagedPolicy.from_aws_managed_policy_name(
                    "service-role/AWS_ConfigRole"
                ),
            ],
        )

        # -----------------------------------------------------------------
        # AWS Config -- S3 delivery bucket
        # -----------------------------------------------------------------
        config_bucket = s3.Bucket(
            self,
            "ConfigBucket",
            versioned=True,
            encryption=s3.BucketEncryption.S3_MANAGED,
            block_public_access=s3.BlockPublicAccess.BLOCK_ALL,
            removal_policy=cdk.RemovalPolicy.RETAIN,
            auto_delete_objects=False,
            lifecycle_rules=[
                s3.LifecycleRule(
                    id="TransitionToIA",
                    transitions=[
                        s3.Transition(
                            storage_class=s3.StorageClass.INFREQUENT_ACCESS,
                            transition_after=cdk.Duration.days(90),
                        ),
                    ],
                    expiration=cdk.Duration.days(365),
                ),
            ],
        )

        config_bucket.add_to_resource_policy(
            iam.PolicyStatement(
                sid="AllowConfigBucketAccess",
                effect=iam.Effect.ALLOW,
                principals=[iam.ServicePrincipal("config.amazonaws.com")],
                actions=["s3:GetBucketAcl", "s3:ListBucket"],
                resources=[config_bucket.bucket_arn],
            )
        )
        config_bucket.add_to_resource_policy(
            iam.PolicyStatement(
                sid="AllowConfigBucketDelivery",
                effect=iam.Effect.ALLOW,
                principals=[iam.ServicePrincipal("config.amazonaws.com")],
                actions=["s3:PutObject"],
                resources=[f"{config_bucket.bucket_arn}/AWSLogs/{self.account}/Config/*"],
                conditions={
                    "StringEquals": {
                        "s3:x-amz-acl": "bucket-owner-full-control",
                    }
                },
            )
        )

        # -----------------------------------------------------------------
        # AWS Config -- Configuration recorder and delivery channel
        # -----------------------------------------------------------------
        recorder = config.CfnConfigurationRecorder(
            self,
            "ConfigRecorder",
            role_arn=config_role.role_arn,
            recording_group=config.CfnConfigurationRecorder.RecordingGroupProperty(
                all_supported=False,
                include_global_resource_types=False,
                resource_types=[
                    "AWS::EC2::Instance",
                    "AWS::EC2::SecurityGroup",
                    "AWS::IAM::Role",
                    "AWS::IAM::Policy",
                    "AWS::IAM::User",
                    "AWS::S3::Bucket",
                    "AWS::Lambda::Function",
                    "AWS::ElasticLoadBalancingV2::LoadBalancer",
                    "AWS::SecretsManager::Secret",
                ],
            ),
        )

        delivery_channel = config.CfnDeliveryChannel(
            self,
            "ConfigDeliveryChannel",
            s3_bucket_name=config_bucket.bucket_name,
            config_snapshot_delivery_properties=config.CfnDeliveryChannel.ConfigSnapshotDeliveryPropertiesProperty(
                delivery_frequency="TwentyFour_Hours",
            ),
        )
        # No explicit dependency between recorder and delivery channel.
        # CFN creates both in parallel: the recorder waits for the
        # delivery channel to appear, and the delivery channel needs
        # the recorder to exist. Parallel creation resolves the deadlock.

        # -----------------------------------------------------------------
        # AWS Config -- Managed rules
        # -----------------------------------------------------------------
        managed_rules = {
            "Ec2ImdsV2Check": "EC2_IMDSV2_CHECK",
            "RestrictedSsh": "INCOMING_SSH_DISABLED",
            "SecretsManagerRotation": "SECRETSMANAGER_ROTATION_ENABLED_CHECK",
            "GuardDutyEnabled": "GUARDDUTY_ENABLED_CENTRALIZED",
        }

        for logical_id, rule_identifier in managed_rules.items():
            rule = config.ManagedRule(
                self,
                logical_id,
                identifier=rule_identifier,
            )
            rule.node.add_dependency(recorder)
            rule.node.add_dependency(delivery_channel)

        # -----------------------------------------------------------------
        # Security Hub
        # -----------------------------------------------------------------
        hub = securityhub.CfnHub(
            self,
            "SecurityHub",
            enable_default_standards=False,
        )

        # Enable AWS Foundational Security Best Practices standard
        securityhub.CfnStandard(
            self,
            "FoundationalBestPractices",
            standards_arn=(
                f"arn:aws:securityhub:{self.region}::standards/"
                "aws-foundational-security-best-practices/v/1.0.0"
            ),
        ).add_dependency(hub)

        # -----------------------------------------------------------------
        # EventBridge -- Security Hub HIGH/CRITICAL findings -> SNS
        # -----------------------------------------------------------------
        sechub_rule = events.Rule(
            self,
            "SecurityHubHighCriticalRule",
            description="Route Security Hub HIGH and CRITICAL findings to the SNS security alerts topic",
            event_pattern=events.EventPattern(
                source=["aws.securityhub"],
                detail_type=["Security Hub Findings - Imported"],
                detail={
                    "findings": {
                        "Severity": {
                            "Label": ["HIGH", "CRITICAL"],
                        }
                    }
                },
            ),
        )
        sechub_rule.add_target(targets.SnsTopic(sns_topic))

        # -----------------------------------------------------------------
        # Tags
        # -----------------------------------------------------------------
        cdk.Tags.of(self).add("Stack", "Compliance")
