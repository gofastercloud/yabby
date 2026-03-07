"""BackupStack -- AWS Backup vault, plan, and notifications for EC2 instance.

Constructor takes:
    instance   -- ec2.Instance from ComputeStack
    sns_topic  -- sns.Topic from SecurityStack

No exports.
"""

import aws_cdk as cdk
from aws_cdk import (
    Stack,
    aws_backup as backup,
    aws_ec2 as ec2,
    aws_events as events,
    aws_events_targets as targets,
    aws_kms as kms,
    aws_sns as sns,
)
from constructs import Construct


class BackupStack(Stack):
    """AWS Backup configuration for the OpenDeclawed EC2 instance."""

    def __init__(
        self,
        scope: Construct,
        construct_id: str,
        *,
        instance: ec2.Instance,
        sns_topic: sns.Topic,
        **kwargs,
    ) -> None:
        super().__init__(scope, construct_id, **kwargs)

        # -----------------------------------------------------------------
        # Context values
        # -----------------------------------------------------------------
        daily_retention_days: int = int(
            self.node.try_get_context("backup_daily_retention_days")
        )
        weekly_retention_weeks: int = int(
            self.node.try_get_context("backup_weekly_retention_weeks")
        )

        # -----------------------------------------------------------------
        # KMS Key -- customer-managed key for backup vault encryption
        # -----------------------------------------------------------------
        backup_key = kms.Key(
            self,
            "BackupKey",
            alias="alias/openclaw-backup",
            description="Customer-managed key for OpenDeclawed backup vault encryption",
            enable_key_rotation=True,
            removal_policy=cdk.RemovalPolicy.RETAIN,
        )

        # -----------------------------------------------------------------
        # AWS Backup Vault
        # -----------------------------------------------------------------
        vault = backup.BackupVault(
            self,
            "BackupVault",
            backup_vault_name="openclaw-vault",
            encryption_key=backup_key,
            removal_policy=cdk.RemovalPolicy.RETAIN,
            notification_topic=sns_topic,
            notification_events=[
                backup.BackupVaultEvents.BACKUP_JOB_COMPLETED,
                backup.BackupVaultEvents.BACKUP_JOB_FAILED,
            ],
        )

        # -----------------------------------------------------------------
        # Vault Lock -- governance mode (changeable for 365 days)
        # -----------------------------------------------------------------
        cfn_vault = vault.node.default_child
        cfn_vault.add_property_override(
            "LockConfiguration",
            {
                "MinRetentionDays": daily_retention_days,
                "MaxRetentionDays": weekly_retention_weeks * 7 + 1,
                "ChangeableForDays": 365,
            },
        )

        # -----------------------------------------------------------------
        # Backup Plan
        # -----------------------------------------------------------------
        plan = backup.BackupPlan(
            self,
            "BackupPlan",
            backup_plan_name="openclaw-backup-plan",
        )

        # Daily rule -- 2:00 AM AEST = 15:00 UTC (previous day)
        plan.add_rule(
            backup.BackupPlanRule(
                rule_name="DailyBackup",
                backup_vault=vault,
                schedule_expression=events.Schedule.cron(
                    hour="15",
                    minute="0",
                ),
                delete_after=cdk.Duration.days(daily_retention_days),
            )
        )

        # Weekly rule -- Sunday 2:00 AM AEST = Saturday 15:00 UTC
        plan.add_rule(
            backup.BackupPlanRule(
                rule_name="WeeklyBackup",
                backup_vault=vault,
                schedule_expression=events.Schedule.cron(
                    hour="15",
                    minute="0",
                    week_day="SAT",
                ),
                delete_after=cdk.Duration.days(weekly_retention_weeks * 7),
            )
        )

        # -----------------------------------------------------------------
        # Backup Selection -- target EC2 instance by ARN
        # -----------------------------------------------------------------
        plan.add_selection(
            "BackupSelection",
            resources=[
                backup.BackupResource.from_ec2_instance(instance),
            ],
        )

        # -----------------------------------------------------------------
        # EventBridge -- backup job events -> SNS
        # -----------------------------------------------------------------
        backup_event_rule = events.Rule(
            self,
            "BackupEventRule",
            description="Route AWS Backup job completion and failure events to the SNS security alerts topic",
            event_pattern=events.EventPattern(
                source=["aws.backup"],
                detail_type=["Backup Job State Change"],
                detail={
                    "state": ["COMPLETED", "FAILED"],
                },
            ),
        )
        backup_event_rule.add_target(targets.SnsTopic(sns_topic))

        # -----------------------------------------------------------------
        # Tags
        # -----------------------------------------------------------------
        cdk.Tags.of(self).add("Project", "OpenDeclawed")
        cdk.Tags.of(self).add("Stack", "Backup")
