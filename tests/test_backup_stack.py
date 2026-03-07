"""Tests for BackupStack."""

import json

import aws_cdk.assertions as assertions

from tests.conftest import get_template


class TestBackupSnapshot:
    def test_snapshot(self, backup_stack, snapshot):
        template = get_template(backup_stack)
        snapshot.assert_match(
            json.dumps(template, indent=2, sort_keys=True),
            "backup_stack.json",
        )


class TestBackupAssertions:
    def test_backup_vault_created(self, backup_stack):
        template = assertions.Template.from_stack(backup_stack)
        template.resource_count_is("AWS::Backup::BackupVault", 1)

    def test_backup_plan_created(self, backup_stack):
        template = assertions.Template.from_stack(backup_stack)
        template.resource_count_is("AWS::Backup::BackupPlan", 1)

    def test_backup_selection_created(self, backup_stack):
        template = assertions.Template.from_stack(backup_stack)
        template.resource_count_is("AWS::Backup::BackupSelection", 1)

    def test_backup_vault_kms_encrypted(self, backup_stack):
        template = assertions.Template.from_stack(backup_stack)
        template.has_resource_properties(
            "AWS::Backup::BackupVault",
            {
                "EncryptionKeyArn": assertions.Match.any_value(),
            },
        )

    def test_kms_key_rotation_enabled(self, backup_stack):
        template = assertions.Template.from_stack(backup_stack)
        template.has_resource_properties(
            "AWS::KMS::Key",
            {"EnableKeyRotation": True},
        )

    def test_backup_plan_has_two_rules(self, backup_stack):
        """Should have daily and weekly backup rules."""
        template = assertions.Template.from_stack(backup_stack)
        resources = template.to_json()["Resources"]
        for resource in resources.values():
            if resource["Type"] == "AWS::Backup::BackupPlan":
                rules = resource["Properties"]["BackupPlan"]["BackupPlanRule"]
                assert len(rules) == 2, f"Expected 2 backup rules, got {len(rules)}"

    def test_vault_lock_configured(self, backup_stack):
        """Vault should have lock configuration."""
        template = assertions.Template.from_stack(backup_stack)
        template.has_resource_properties(
            "AWS::Backup::BackupVault",
            {
                "LockConfiguration": assertions.Match.object_like({
                    "MinRetentionDays": 7,
                }),
            },
        )
