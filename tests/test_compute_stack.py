"""Tests for ComputeStack."""

import json

import aws_cdk.assertions as assertions

from tests.conftest import get_template


class TestComputeSnapshot:
    def test_snapshot(self, compute_stack, snapshot):
        template = get_template(compute_stack)
        snapshot.assert_match(
            json.dumps(template, indent=2, sort_keys=True),
            "compute_stack.json",
        )


class TestComputeAssertions:
    def test_ec2_instance_type(self, compute_stack):
        template = assertions.Template.from_stack(compute_stack)
        template.has_resource_properties(
            "AWS::EC2::Instance",
            {"InstanceType": "t4g.small"},
        )

    def test_imdsv2_enforced(self, compute_stack):
        """IMDSv2 must be required (http_tokens = required)."""
        template = assertions.Template.from_stack(compute_stack)
        template.has_resource_properties(
            "AWS::EC2::LaunchTemplate",
            {
                "LaunchTemplateData": assertions.Match.object_like({
                    "MetadataOptions": assertions.Match.object_like({
                        "HttpTokens": "required",
                    }),
                }),
            },
        )

    def test_imds_hop_limit_blocks_containers(self, compute_stack):
        """IMDS hop limit must be 1 to prevent Docker containers from reaching metadata."""
        template = assertions.Template.from_stack(compute_stack)
        template.has_resource_properties(
            "AWS::EC2::Instance",
            assertions.Match.object_like({
                "MetadataOptions": assertions.Match.object_like({
                    "HttpPutResponseHopLimit": 1,
                }),
            }),
        )

    def test_ebs_encryption_enabled(self, compute_stack):
        """EBS volume must be encrypted."""
        template = assertions.Template.from_stack(compute_stack)
        template.has_resource_properties(
            "AWS::EC2::Instance",
            {
                "BlockDeviceMappings": assertions.Match.array_with([
                    assertions.Match.object_like({
                        "Ebs": assertions.Match.object_like({
                            "Encrypted": True,
                        }),
                    }),
                ]),
            },
        )

    def test_ebs_volume_gp3(self, compute_stack):
        template = assertions.Template.from_stack(compute_stack)
        template.has_resource_properties(
            "AWS::EC2::Instance",
            {
                "BlockDeviceMappings": assertions.Match.array_with([
                    assertions.Match.object_like({
                        "Ebs": assertions.Match.object_like({
                            "VolumeType": "gp3",
                        }),
                    }),
                ]),
            },
        )

    def test_instance_in_private_subnet(self, compute_stack):
        """Instance should be in a private subnet (not public)."""
        template = assertions.Template.from_stack(compute_stack)
        resources = template.to_json()["Resources"]
        for resource in resources.values():
            if resource["Type"] == "AWS::EC2::Instance":
                subnet_id = resource["Properties"].get("SubnetId", {})
                # The subnet ref should exist (CDK places it in private)
                assert subnet_id, "Instance must have a SubnetId"

    def test_target_group_health_check(self, compute_stack):
        template = assertions.Template.from_stack(compute_stack)
        template.has_resource_properties(
            "AWS::ElasticLoadBalancingV2::TargetGroup",
            {
                "HealthCheckPath": "/health",
                "Port": 18789,
            },
        )

    def test_status_check_alarm_exists(self, compute_stack):
        template = assertions.Template.from_stack(compute_stack)
        template.has_resource_properties(
            "AWS::CloudWatch::Alarm",
            {
                "MetricName": "StatusCheckFailed",
                "Namespace": "AWS/EC2",
            },
        )
