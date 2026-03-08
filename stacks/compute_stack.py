"""ComputeStack -- EC2 instance, ALB target registration, and health alarm.

Exports:
    self.instance -- ec2.Instance used by downstream stacks (e.g. BackupStack)
"""

from pathlib import Path

import aws_cdk as cdk
from aws_cdk import (
    Stack,
    aws_cloudwatch as cloudwatch,
    aws_cloudwatch_actions as cw_actions,
    aws_ec2 as ec2,
    aws_elasticloadbalancingv2 as elbv2,
    aws_elasticloadbalancingv2_targets as targets,
    aws_iam as iam,
    aws_sns as sns,
)
from constructs import Construct


class ComputeStack(Stack):
    """EC2 compute instance for OpenDeclawed, registered behind the ALB."""

    def __init__(
        self,
        scope: Construct,
        construct_id: str,
        *,
        vpc: ec2.IVpc,
        ec2_sg: ec2.ISecurityGroup,
        instance_role: iam.IRole,
        sns_topic: sns.ITopic,
        **kwargs,
    ) -> None:
        super().__init__(scope, construct_id, **kwargs)

        # -----------------------------------------------------------------
        # Context values
        # -----------------------------------------------------------------
        instance_type_name: str = self.node.try_get_context("instance_type")
        openclaw_port: int = int(self.node.try_get_context("openclaw_port"))

        # -----------------------------------------------------------------
        # UserData -- loaded from scripts/userdata.sh
        # -----------------------------------------------------------------
        import hashlib
        user_data = ec2.UserData.for_linux()
        userdata_path = Path(__file__).resolve().parent.parent / "scripts" / "userdata.sh"
        userdata_content = userdata_path.read_text()
        userdata_hash = hashlib.sha256(userdata_content.encode()).hexdigest()[:12]
        user_data.add_commands(userdata_content)

        # -----------------------------------------------------------------
        # EC2 Instance
        # -----------------------------------------------------------------
        self.instance = ec2.Instance(
            self,
            "Instance",
            instance_type=ec2.InstanceType(instance_type_name),
            machine_image=ec2.MachineImage.latest_amazon_linux2023(
                cpu_type=ec2.AmazonLinuxCpuType.ARM_64,
            ),
            vpc=vpc,
            vpc_subnets=ec2.SubnetSelection(
                subnet_type=ec2.SubnetType.PRIVATE_WITH_EGRESS,
            ),
            security_group=ec2_sg,
            role=instance_role,
            user_data=user_data,
            require_imdsv2=True,
            instance_name="openclaw-instance",
            block_devices=[
                ec2.BlockDevice(
                    device_name="/dev/xvda",
                    volume=ec2.BlockDeviceVolume.ebs(
                        30,
                        volume_type=ec2.EbsDeviceVolumeType.GP3,
                        encrypted=True,
                    ),
                ),
            ],
        )

        # Set IMDS hop limit to 1 -- prevents Docker containers from reaching
        # the metadata service (IMDSv2 PUT response is dropped at the bridge hop).
        # This is defense-in-depth alongside iptables DOCKER-USER chain rules.
        cfn_instance = self.instance.instance
        cfn_instance.add_property_override(
            "MetadataOptions.HttpPutResponseHopLimit", 1
        )
        # Tag with userdata hash to force instance replacement on userdata changes
        cdk.Tags.of(self.instance).add("UserdataHash", userdata_hash)

        # -----------------------------------------------------------------
        # Target Group (owned here to avoid cross-stack circular refs)
        # -----------------------------------------------------------------
        self.target_group = elbv2.ApplicationTargetGroup(
            self,
            "TargetGroup",
            vpc=vpc,
            port=openclaw_port,
            protocol=elbv2.ApplicationProtocol.HTTP,
            target_type=elbv2.TargetType.INSTANCE,
            health_check=elbv2.HealthCheck(
                path="/health",
                protocol=elbv2.Protocol.HTTP,
                healthy_threshold_count=2,
                unhealthy_threshold_count=3,
                interval=cdk.Duration.seconds(30),
                timeout=cdk.Duration.seconds(5),
            ),
        )
        self.target_group.add_target(
            targets.InstanceTarget(self.instance, port=openclaw_port)
        )

        # -----------------------------------------------------------------
        # EC2 Health Alarm -- StatusCheckFailed
        # -----------------------------------------------------------------
        alert_topic = sns_topic

        status_check_alarm = cloudwatch.Alarm(
            self,
            "StatusCheckFailedAlarm",
            alarm_name=f"{construct_id}-StatusCheckFailed",
            alarm_description=(
                "EC2 instance failed system or instance status check"
            ),
            metric=cloudwatch.Metric(
                namespace="AWS/EC2",
                metric_name="StatusCheckFailed",
                dimensions_map={
                    "InstanceId": self.instance.instance_id,
                },
                period=cdk.Duration.minutes(1),
                statistic="Maximum",
            ),
            threshold=1,
            evaluation_periods=2,
            comparison_operator=cloudwatch.ComparisonOperator.GREATER_THAN_OR_EQUAL_TO_THRESHOLD,
            treat_missing_data=cloudwatch.TreatMissingData.BREACHING,
        )

        status_check_alarm.add_alarm_action(
            cw_actions.SnsAction(alert_topic)
        )

        # -----------------------------------------------------------------
        # Tags
        # -----------------------------------------------------------------
        cdk.Tags.of(self).add("Stack", "Compute")
