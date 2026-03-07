"""Tests for ComplianceStack."""

import json

import aws_cdk.assertions as assertions

from tests.conftest import get_template


class TestComplianceSnapshot:
    def test_snapshot(self, compliance_stack, snapshot):
        template = get_template(compliance_stack)
        snapshot.assert_match(
            json.dumps(template, indent=2, sort_keys=True),
            "compliance_stack.json",
        )


class TestComplianceAssertions:
    def test_config_recorder_exists(self, compliance_stack):
        template = assertions.Template.from_stack(compliance_stack)
        template.resource_count_is("AWS::Config::ConfigurationRecorder", 1)

    def test_config_delivery_channel_exists(self, compliance_stack):
        template = assertions.Template.from_stack(compliance_stack)
        template.resource_count_is("AWS::Config::DeliveryChannel", 1)

    def test_security_hub_enabled(self, compliance_stack):
        template = assertions.Template.from_stack(compliance_stack)
        template.resource_count_is("AWS::SecurityHub::Hub", 1)

    def test_config_bucket_blocks_public_access(self, compliance_stack):
        template = assertions.Template.from_stack(compliance_stack)
        template.has_resource_properties(
            "AWS::S3::Bucket",
            {
                "PublicAccessBlockConfiguration": {
                    "BlockPublicAcls": True,
                    "BlockPublicPolicy": True,
                    "IgnorePublicAcls": True,
                    "RestrictPublicBuckets": True,
                },
            },
        )

    def test_config_bucket_has_lifecycle_rules(self, compliance_stack):
        template = assertions.Template.from_stack(compliance_stack)
        template.has_resource_properties(
            "AWS::S3::Bucket",
            {
                "LifecycleConfiguration": assertions.Match.object_like({
                    "Rules": assertions.Match.array_with([
                        assertions.Match.object_like({
                            "ExpirationInDays": 365,
                            "Status": "Enabled",
                        }),
                    ]),
                }),
            },
        )

    def test_config_managed_rules_count(self, compliance_stack):
        """Should have 4 AWS Config managed rules."""
        template = assertions.Template.from_stack(compliance_stack)
        template.resource_count_is("AWS::Config::ConfigRule", 4)

    def test_security_hub_fsbp_standard(self, compliance_stack):
        template = assertions.Template.from_stack(compliance_stack)
        template.resource_count_is("AWS::SecurityHub::Standard", 1)

    def test_config_recorder_scoped_resources(self, compliance_stack):
        """Config recorder should not record all resource types."""
        template = assertions.Template.from_stack(compliance_stack)
        template.has_resource_properties(
            "AWS::Config::ConfigurationRecorder",
            {
                "RecordingGroup": assertions.Match.object_like({
                    "AllSupported": False,
                    "ResourceTypes": assertions.Match.any_value(),
                }),
            },
        )
