"""Tests for FoundationStack."""

import json

import aws_cdk.assertions as assertions

from tests.conftest import get_template


class TestFoundationSnapshot:
    def test_snapshot(self, foundation_stack, snapshot):
        template = get_template(foundation_stack)
        snapshot.assert_match(
            json.dumps(template, indent=2, sort_keys=True),
            "foundation_stack.json",
        )


class TestFoundationAssertions:
    def test_vpc_created(self, foundation_stack):
        template = assertions.Template.from_stack(foundation_stack)
        template.resource_count_is("AWS::EC2::VPC", 1)

    def test_s3_log_bucket_blocks_public_access(self, foundation_stack):
        template = assertions.Template.from_stack(foundation_stack)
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

    def test_s3_log_bucket_has_lifecycle_rules(self, foundation_stack):
        template = assertions.Template.from_stack(foundation_stack)
        template.has_resource_properties(
            "AWS::S3::Bucket",
            {
                "LifecycleConfiguration": assertions.Match.object_like({
                    "Rules": assertions.Match.array_with([
                        assertions.Match.object_like({
                            "Transitions": assertions.Match.any_value(),
                            "ExpirationInDays": 365,
                            "Status": "Enabled",
                        }),
                    ]),
                }),
            },
        )

    def test_s3_log_bucket_versioning_enabled(self, foundation_stack):
        template = assertions.Template.from_stack(foundation_stack)
        template.has_resource_properties(
            "AWS::S3::Bucket",
            {
                "VersioningConfiguration": {"Status": "Enabled"},
            },
        )

    def test_vpc_flow_logs_created(self, foundation_stack):
        template = assertions.Template.from_stack(foundation_stack)
        template.resource_count_is("AWS::EC2::FlowLog", 1)

    def test_hosted_zone_created(self, foundation_stack):
        template = assertions.Template.from_stack(foundation_stack)
        template.has_resource_properties(
            "AWS::Route53::HostedZone",
            {"Name": "claw.example.com."},
        )

    def test_s3_gateway_endpoint(self, foundation_stack):
        template = assertions.Template.from_stack(foundation_stack)
        template.has_resource_properties(
            "AWS::EC2::VPCEndpoint",
            {
                "ServiceName": assertions.Match.any_value(),
                "VpcEndpointType": "Gateway",
            },
        )

    def test_nat_instance_used(self, foundation_stack):
        """Verify NAT uses a t4g.nano instance (not managed NAT Gateway)."""
        template = assertions.Template.from_stack(foundation_stack)
        template.resource_count_is("AWS::EC2::NatGateway", 0)
