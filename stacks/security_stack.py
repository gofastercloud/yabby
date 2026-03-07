"""SecurityStack -- Security groups, IAM instance role, GuardDuty, SSM session
logging, detection rules, and SNS alerts.

Constructor takes:
    vpc        -- ec2.Vpc from FoundationStack
    log_bucket -- s3.Bucket from FoundationStack

Exports:
    self.alb_sg           -- ec2.SecurityGroup for the Application Load Balancer
    self.ec2_sg           -- ec2.SecurityGroup for EC2 instances
    self.instance_role    -- iam.Role assumed by EC2 (SSM + CloudWatch + Bedrock)
    self.instance_profile -- iam.InstanceProfile wrapping instance_role
    self.sns_topic        -- sns.Topic for security alerts
"""

import aws_cdk as cdk
from aws_cdk import (
    Stack,
    aws_ec2 as ec2,
    aws_events as events,
    aws_events_targets as targets,
    aws_guardduty as guardduty,
    aws_iam as iam,
    aws_kms as kms,
    aws_logs as logs,
    aws_s3 as s3,
    aws_sns as sns,
    aws_sns_subscriptions as subscriptions,
    aws_ssm as ssm,
)
from constructs import Construct


class SecurityStack(Stack):
    """Security controls for the OpenDeclawed platform."""

    def __init__(
        self,
        scope: Construct,
        construct_id: str,
        *,
        vpc: ec2.Vpc,
        log_bucket: s3.Bucket,
        **kwargs,
    ) -> None:
        super().__init__(scope, construct_id, **kwargs)

        # ---------------------------------------------------------------------
        # Context values
        # ---------------------------------------------------------------------
        openclaw_port: int = int(self.node.try_get_context("openclaw_port"))
        vpc_cidr: str = self.node.try_get_context("vpc_cidr")

        # ---------------------------------------------------------------------
        # Security Groups
        # ---------------------------------------------------------------------

        # ALB security group -- public-facing HTTPS
        self.alb_sg = ec2.SecurityGroup(
            self,
            "AlbSg",
            vpc=vpc,
            description="ALB security group -- allows inbound HTTPS from the internet",
            allow_all_outbound=False,
        )
        self.alb_sg.add_ingress_rule(
            peer=ec2.Peer.any_ipv4(),
            connection=ec2.Port.tcp(443),
            description="HTTPS from anywhere",
        )

        # EC2 security group -- private, receives traffic from ALB only
        self.ec2_sg = ec2.SecurityGroup(
            self,
            "Ec2Sg",
            vpc=vpc,
            description="EC2 security group -- accepts traffic from ALB on openclaw port",
            allow_all_outbound=False,
        )

        # ALB -> EC2 on openclaw_port
        self.ec2_sg.add_ingress_rule(
            peer=self.alb_sg,
            connection=ec2.Port.tcp(openclaw_port),
            description=f"Inbound from ALB on port {openclaw_port}",
        )

        # EC2 -> outbound HTTPS (SSM, Secrets Manager, CloudWatch, Bedrock via NAT)
        self.ec2_sg.add_egress_rule(
            peer=ec2.Peer.any_ipv4(),
            connection=ec2.Port.tcp(443),
            description="HTTPS outbound via NAT for AWS services",
        )

        # ALB -> EC2 outbound rule
        self.alb_sg.add_egress_rule(
            peer=self.ec2_sg,
            connection=ec2.Port.tcp(openclaw_port),
            description=f"Outbound to EC2 on port {openclaw_port}",
        )

        # ---------------------------------------------------------------------
        # IAM Instance Role
        # ---------------------------------------------------------------------
        self.instance_role = iam.Role(
            self,
            "InstanceRole",
            assumed_by=iam.ServicePrincipal("ec2.amazonaws.com"),
            description="EC2 instance role for OpenDeclawed -- SSM, CloudWatch Logs, Bedrock",
            managed_policies=[
                iam.ManagedPolicy.from_aws_managed_policy_name(
                    "AmazonSSMManagedInstanceCore"
                ),
            ],
        )

        # Inline policy -- CloudWatch Logs
        self.instance_role.add_to_policy(
            iam.PolicyStatement(
                sid="CloudWatchLogs",
                effect=iam.Effect.ALLOW,
                actions=[
                    "logs:CreateLogGroup",
                    "logs:CreateLogStream",
                    "logs:PutLogEvents",
                ],
                resources=["*"],
                conditions={
                    "StringEquals": {
                        "aws:RequestedRegion": self.region,
                    }
                },
            )
        )

        # Inline policy -- Bedrock InvokeModel
        bedrock_model_id = self.node.try_get_context("bedrock_model_id")
        bedrock_model_arn = (
            f"arn:aws:bedrock:{self.region}::foundation-model/{bedrock_model_id}"
        )
        self.instance_role.add_to_policy(
            iam.PolicyStatement(
                sid="BedrockInvoke",
                effect=iam.Effect.ALLOW,
                actions=[
                    "bedrock:InvokeModel",
                    "bedrock:InvokeModelWithResponseStream",
                ],
                resources=[bedrock_model_arn],
            )
        )

        # Instance profile
        self.instance_profile = iam.InstanceProfile(
            self,
            "InstanceProfile",
            role=self.instance_role,
            instance_profile_name=f"OpenDeclawed-InstanceProfile-{self.region}",
        )

        # ---------------------------------------------------------------------
        # Customer-managed KMS key for application secrets
        # ---------------------------------------------------------------------
        secrets_key = kms.Key(
            self,
            "SecretsKey",
            alias="alias/openclaw-secrets",
            description="Customer-managed key for OpenClaw application secrets",
            enable_key_rotation=True,
            removal_policy=cdk.RemovalPolicy.RETAIN,
        )
        secrets_key.grant_decrypt(self.instance_role)

        # ---------------------------------------------------------------------
        # SNS Topic -- security alerts
        # ---------------------------------------------------------------------
        self.sns_topic = sns.Topic(
            self,
            "SecurityAlertsTopic",
            topic_name="openclaw-security-alerts",
            display_name="OpenDeclawed Security Alerts",
        )
        self.sns_topic.apply_removal_policy(cdk.RemovalPolicy.RETAIN)

        # SMS subscription from SSM parameter
        mobile_number = ssm.StringParameter.value_for_string_parameter(
            self,
            "/openclaw/owner/mobile",
        )
        self.sns_topic.add_subscription(
            subscriptions.SmsSubscription(mobile_number)
        )

        # ---------------------------------------------------------------------
        # GuardDuty
        # ---------------------------------------------------------------------
        guardduty.CfnDetector(
            self,
            "Detector",
            enable=True,
        )

        # EventBridge rule -- GuardDuty findings -> SNS
        guardduty_rule = events.Rule(
            self,
            "GuardDutyFindingsRule",
            description="Route GuardDuty findings to the OpenDeclawed SNS security alerts topic",
            event_pattern=events.EventPattern(
                source=["aws.guardduty"],
                detail_type=["GuardDuty Finding"],
            ),
        )
        guardduty_rule.add_target(targets.SnsTopic(self.sns_topic))

        # ---------------------------------------------------------------------
        # SSM Session Manager Logging
        # ---------------------------------------------------------------------
        ssm_session_log_group = logs.LogGroup(
            self,
            "SsmSessionLogGroup",
            log_group_name="/openclaw/ssm-sessions",
            retention=logs.RetentionDays.THREE_MONTHS,
            removal_policy=cdk.RemovalPolicy.RETAIN,
        )

        # Grant instance role permission to write session logs to S3
        log_bucket.grant_write(self.instance_role, "ssm-sessions/*")
        log_bucket.grant_read(
            self.instance_role, objects_key_pattern="ssm-sessions/*"
        )

        # SSM Document -- configures Session Manager to log to CW + S3
        ssm.CfnDocument(
            self,
            "SessionManagerPreferences",
            document_type="Session",
            name="SSM-SessionManagerRunShell",
            content={
                "schemaVersion": "1.0",
                "description": "OpenDeclawed Session Manager logging config",
                "sessionType": "Standard_Stream",
                "inputs": {
                    "s3BucketName": log_bucket.bucket_name,
                    "s3KeyPrefix": "ssm-sessions",
                    "s3EncryptionEnabled": True,
                    "cloudWatchLogGroupName": ssm_session_log_group.log_group_name,
                    "cloudWatchEncryptionEnabled": False,
                    "cloudWatchStreamingEnabled": True,
                    "idleSessionTimeout": "20",
                    "maxSessionDuration": "60",
                    "shellProfile": {
                        "linux": "exec /bin/bash",
                    },
                },
            },
        )

        # ---------------------------------------------------------------------
        # EventBridge Detection Rules
        # ---------------------------------------------------------------------

        # SSM session start/stop
        events.Rule(
            self,
            "SsmSessionRule",
            description="Alert on SSM session start/stop on OpenDeclawed instance",
            event_pattern=events.EventPattern(
                source=["aws.ssm"],
                detail_type=["AWS API Call via CloudTrail"],
                detail={
                    "eventName": [
                        "StartSession",
                        "TerminateSession",
                        "ResumeSession",
                    ],
                },
            ),
        ).add_target(targets.SnsTopic(self.sns_topic))

        # Security group changes
        events.Rule(
            self,
            "SgChangeRule",
            description="Alert on security group modifications",
            event_pattern=events.EventPattern(
                source=["aws.ec2"],
                detail_type=["AWS API Call via CloudTrail"],
                detail={
                    "eventName": [
                        "AuthorizeSecurityGroupIngress",
                        "AuthorizeSecurityGroupEgress",
                        "RevokeSecurityGroupIngress",
                        "RevokeSecurityGroupEgress",
                        "CreateSecurityGroup",
                        "DeleteSecurityGroup",
                    ],
                },
            ),
        ).add_target(targets.SnsTopic(self.sns_topic))

        # IAM role and policy changes
        events.Rule(
            self,
            "IamChangeRule",
            description="Alert on IAM role/policy changes",
            event_pattern=events.EventPattern(
                source=["aws.iam"],
                detail_type=["AWS API Call via CloudTrail"],
                detail={
                    "eventName": [
                        "CreateRole",
                        "DeleteRole",
                        "AttachRolePolicy",
                        "DetachRolePolicy",
                        "PutRolePolicy",
                        "DeleteRolePolicy",
                        "UpdateAssumeRolePolicy",
                        "CreateUser",
                        "CreateAccessKey",
                        "AddUserToGroup",
                    ],
                },
            ),
        ).add_target(targets.SnsTopic(self.sns_topic))

        # ALB listener and target group changes
        events.Rule(
            self,
            "AlbChangeRule",
            description="Alert on ALB listener and auth config changes",
            event_pattern=events.EventPattern(
                source=["aws.elasticloadbalancing"],
                detail_type=["AWS API Call via CloudTrail"],
                detail={
                    "eventName": [
                        "CreateListener",
                        "ModifyListener",
                        "DeleteListener",
                        "ModifyTargetGroupAttributes",
                        "CreateRule",
                        "ModifyRule",
                        "DeleteRule",
                    ],
                },
            ),
        ).add_target(targets.SnsTopic(self.sns_topic))

        # Instance profile changes
        events.Rule(
            self,
            "InstanceProfileChangeRule",
            description="Alert on instance profile changes",
            event_pattern=events.EventPattern(
                source=["aws.iam"],
                detail_type=["AWS API Call via CloudTrail"],
                detail={
                    "eventName": [
                        "AddRoleToInstanceProfile",
                        "RemoveRoleFromInstanceProfile",
                        "CreateInstanceProfile",
                        "DeleteInstanceProfile",
                    ],
                },
            ),
        ).add_target(targets.SnsTopic(self.sns_topic))

        # ---------------------------------------------------------------------
        # Tags
        # ---------------------------------------------------------------------
        cdk.Tags.of(self).add("Project", "OpenDeclawed")
        cdk.Tags.of(self).add("Stack", "Security")
