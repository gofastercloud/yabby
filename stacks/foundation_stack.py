"""FoundationStack -- VPC, VPC endpoints, flow logs, S3 log bucket, and Route53 hosted zone.

Exports:
    self.vpc         -- ec2.Vpc used by all downstream stacks
    self.log_bucket  -- s3.Bucket for ALB access logs and general logging
    self.hosted_zone -- route53.HostedZone for DNS records and ACM validation
"""

import aws_cdk as cdk
from aws_cdk import (
    CfnOutput,
    Stack,
    aws_ec2 as ec2,
    aws_logs as logs,
    aws_route53 as route53,
    aws_s3 as s3,
)
from constructs import Construct


class FoundationStack(Stack):
    """Networking foundation and centralised logging bucket for OpenDeclawed."""

    def __init__(self, scope: Construct, construct_id: str, **kwargs) -> None:
        super().__init__(scope, construct_id, **kwargs)

        # ---------------------------------------------------------------------
        # Context values
        # ---------------------------------------------------------------------
        vpc_cidr: str = self.node.try_get_context("vpc_cidr")
        cloudwatch_retention_days: int = int(
            self.node.try_get_context("cloudwatch_retention_days")
        )
        log_transition_ia_days: int = int(
            self.node.try_get_context("s3_transition_ia_days")
        )
        log_expiration_days: int = int(
            self.node.try_get_context("s3_expiry_days")
        )

        hosted_zone_name: str = (
            self.node.try_get_context("hosted_zone_name")
        )

        # Map numeric retention to the closest aws_logs enum value
        retention_enum = self._resolve_retention(cloudwatch_retention_days)

        # ---------------------------------------------------------------------
        # VPC
        # ---------------------------------------------------------------------
        self.vpc = ec2.Vpc(
            self,
            "Vpc",
            ip_addresses=ec2.IpAddresses.cidr(vpc_cidr),
            max_azs=2,
            enable_dns_support=True,
            enable_dns_hostnames=True,
            subnet_configuration=[
                ec2.SubnetConfiguration(
                    name="Public",
                    subnet_type=ec2.SubnetType.PUBLIC,
                    cidr_mask=24,
                    map_public_ip_on_launch=False,
                ),
                ec2.SubnetConfiguration(
                    name="Private",
                    subnet_type=ec2.SubnetType.PRIVATE_WITH_EGRESS,
                    cidr_mask=24,
                ),
            ],
        )

        # ---------------------------------------------------------------------
        # VPC Endpoints -- security group
        # ---------------------------------------------------------------------
        endpoint_sg = ec2.SecurityGroup(
            self,
            "VpcEndpointSg",
            vpc=self.vpc,
            description="Allow HTTPS from VPC CIDR to VPC interface endpoints",
            allow_all_outbound=False,
        )
        endpoint_sg.add_ingress_rule(
            peer=ec2.Peer.ipv4(vpc_cidr),
            connection=ec2.Port.tcp(443),
            description="HTTPS from VPC CIDR",
        )

        # Private subnets selection for interface endpoints
        private_subnets = ec2.SubnetSelection(
            subnet_type=ec2.SubnetType.PRIVATE_WITH_EGRESS
        )

        # ---------------------------------------------------------------------
        # VPC Endpoints -- Gateway (S3)
        # ---------------------------------------------------------------------
        self.vpc.add_gateway_endpoint(
            "S3Endpoint",
            service=ec2.GatewayVpcEndpointAwsService.S3,
            subnets=[private_subnets],
        )

        # ---------------------------------------------------------------------
        # VPC Endpoints -- Interface
        # ---------------------------------------------------------------------
        interface_endpoints = {
            "SsmEndpoint": ec2.InterfaceVpcEndpointAwsService.SSM,
            "SsmMessagesEndpoint": ec2.InterfaceVpcEndpointAwsService.SSM_MESSAGES,
            "Ec2MessagesEndpoint": ec2.InterfaceVpcEndpointAwsService.EC2_MESSAGES,
            "SecretsManagerEndpoint": ec2.InterfaceVpcEndpointAwsService.SECRETS_MANAGER,
            "CloudWatchLogsEndpoint": ec2.InterfaceVpcEndpointAwsService.CLOUDWATCH_LOGS,
        }

        for logical_id, service in interface_endpoints.items():
            self.vpc.add_interface_endpoint(
                logical_id,
                service=service,
                subnets=private_subnets,
                security_groups=[endpoint_sg],
                private_dns_enabled=True,
            )

        # Bedrock Runtime -- custom endpoint (region-specific)
        self.vpc.add_interface_endpoint(
            "BedrockRuntimeEndpoint",
            service=ec2.InterfaceVpcEndpointService(
                f"com.amazonaws.{self.region}.bedrock-runtime",
                443,
            ),
            subnets=private_subnets,
            security_groups=[endpoint_sg],
            private_dns_enabled=True,
        )

        # ---------------------------------------------------------------------
        # VPC Flow Logs -- CloudWatch Logs
        # ---------------------------------------------------------------------
        flow_log_group = logs.LogGroup(
            self,
            "VpcFlowLogGroup",
            log_group_name=f"/vpc/flowlogs/{construct_id}",
            retention=retention_enum,
            removal_policy=cdk.RemovalPolicy.RETAIN,
        )

        self.vpc.add_flow_log(
            "FlowLogCloudWatch",
            destination=ec2.FlowLogDestination.to_cloud_watch_logs(flow_log_group),
            traffic_type=ec2.FlowLogTrafficType.ALL,
        )

        # ---------------------------------------------------------------------
        # S3 Log Bucket
        # ---------------------------------------------------------------------
        self.log_bucket = s3.Bucket(
            self,
            "LogBucket",
            bucket_name=f"openclaw-logs-{self.account}",
            versioned=True,
            encryption=s3.BucketEncryption.S3_MANAGED,
            block_public_access=s3.BlockPublicAccess.BLOCK_ALL,
            server_access_logs_prefix="access-logs/",
            removal_policy=cdk.RemovalPolicy.RETAIN,
            auto_delete_objects=False,
            lifecycle_rules=[
                s3.LifecycleRule(
                    id="TransitionToIA",
                    transitions=[
                        s3.Transition(
                            storage_class=s3.StorageClass.INFREQUENT_ACCESS,
                            transition_after=cdk.Duration.days(log_transition_ia_days),
                        ),
                    ],
                    expiration=cdk.Duration.days(log_expiration_days),
                ),
            ],
        )

        # ---------------------------------------------------------------------
        # Route53 Hosted Zone (delegated subdomain)
        # ---------------------------------------------------------------------
        self.hosted_zone = route53.PublicHostedZone(
            self,
            "HostedZone",
            zone_name=hosted_zone_name,
            comment="OpenClaw delegated zone — managed by CDK",
        )

        # Output NS records so the user can delegate from the parent zone
        CfnOutput(
            self,
            "NameServers",
            value=cdk.Fn.join(", ", self.hosted_zone.hosted_zone_name_servers),
            description=f"Delegate {hosted_zone_name} to these NS records at your parent DNS",
        )

        # ---------------------------------------------------------------------
        # Tags
        # ---------------------------------------------------------------------
        cdk.Tags.of(self).add("Project", "OpenDeclawed")
        cdk.Tags.of(self).add("Stack", "Foundation")

    # --------------------------------------------------------------------- #
    # Helpers
    # --------------------------------------------------------------------- #
    @staticmethod
    def _resolve_retention(days: int) -> logs.RetentionDays:
        """Return the closest RetentionDays enum value for the given number of days."""
        mapping = {
            1: logs.RetentionDays.ONE_DAY,
            3: logs.RetentionDays.THREE_DAYS,
            5: logs.RetentionDays.FIVE_DAYS,
            7: logs.RetentionDays.ONE_WEEK,
            14: logs.RetentionDays.TWO_WEEKS,
            30: logs.RetentionDays.ONE_MONTH,
            60: logs.RetentionDays.TWO_MONTHS,
            90: logs.RetentionDays.THREE_MONTHS,
            120: logs.RetentionDays.FOUR_MONTHS,
            150: logs.RetentionDays.FIVE_MONTHS,
            180: logs.RetentionDays.SIX_MONTHS,
            365: logs.RetentionDays.ONE_YEAR,
            400: logs.RetentionDays.THIRTEEN_MONTHS,
            545: logs.RetentionDays.EIGHTEEN_MONTHS,
            731: logs.RetentionDays.TWO_YEARS,
            1096: logs.RetentionDays.THREE_YEARS,
            1827: logs.RetentionDays.FIVE_YEARS,
            2192: logs.RetentionDays.SIX_YEARS,
            2557: logs.RetentionDays.SEVEN_YEARS,
            2922: logs.RetentionDays.EIGHT_YEARS,
            3288: logs.RetentionDays.NINE_YEARS,
            3653: logs.RetentionDays.TEN_YEARS,
        }
        if days in mapping:
            return mapping[days]
        # Fall back to the nearest lower value
        valid = sorted(mapping.keys())
        chosen = valid[0]
        for v in valid:
            if v <= days:
                chosen = v
            else:
                break
        return mapping[chosen]
