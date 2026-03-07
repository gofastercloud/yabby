"""SecurityStack -- Security groups, IAM instance role, GuardDuty, and SNS alerts.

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

        # EC2 -> VPC endpoints (HTTPS within VPC CIDR)
        self.ec2_sg.add_egress_rule(
            peer=ec2.Peer.ipv4(vpc_cidr),
            connection=ec2.Port.tcp(443),
            description="HTTPS to VPC endpoints",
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
        # Tags
        # ---------------------------------------------------------------------
        cdk.Tags.of(self).add("Project", "OpenDeclawed")
        cdk.Tags.of(self).add("Stack", "Security")
