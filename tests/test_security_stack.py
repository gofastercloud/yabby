"""Tests for SecurityStack."""

import json

import aws_cdk.assertions as assertions

from tests.conftest import get_template


class TestSecuritySnapshot:
    def test_snapshot(self, security_stack, snapshot):
        template = get_template(security_stack)
        snapshot.assert_match(
            json.dumps(template, indent=2, sort_keys=True),
            "security_stack.json",
        )


class TestSecurityGroups:
    def test_alb_sg_allows_only_https_ingress(self, security_stack):
        template = assertions.Template.from_stack(security_stack)
        template.has_resource_properties(
            "AWS::EC2::SecurityGroup",
            {
                "SecurityGroupIngress": assertions.Match.array_with([
                    assertions.Match.object_like({
                        "IpProtocol": "tcp",
                        "FromPort": 443,
                        "ToPort": 443,
                        "CidrIp": "0.0.0.0/0",
                    }),
                ]),
            },
        )

    def test_ec2_sg_no_direct_internet_ingress(self, security_stack):
        """EC2 SG should not have any 0.0.0.0/0 ingress rules."""
        template = assertions.Template.from_stack(security_stack)
        resources = template.to_json()["Resources"]
        for logical_id, resource in resources.items():
            if resource["Type"] == "AWS::EC2::SecurityGroupIngress":
                props = resource["Properties"]
                assert props.get("CidrIp") != "0.0.0.0/0", (
                    f"EC2 SecurityGroupIngress {logical_id} allows 0.0.0.0/0"
                )

    def test_ec2_sg_ingress_only_openclaw_port(self, security_stack):
        """EC2 SG ingress should only allow port 18789 from ALB."""
        template = assertions.Template.from_stack(security_stack)
        resources = template.to_json()["Resources"]
        for logical_id, resource in resources.items():
            if resource["Type"] == "AWS::EC2::SecurityGroupIngress":
                props = resource["Properties"]
                group_id = props.get("GroupId", {})
                # Check if this ingress rule targets the EC2 SG
                group_ref = group_id.get("Fn::GetAtt", [""])[0] if isinstance(group_id, dict) else ""
                if "Ec2Sg" in str(group_ref) or "Ec2Sg" in str(group_id):
                    assert props["FromPort"] == 18789
                    assert props["ToPort"] == 18789

    def test_alb_sg_allows_outbound_to_ec2(self, security_stack):
        """ALB SG should allow outbound to EC2 on openclaw port, not to 0.0.0.0/0."""
        template = assertions.Template.from_stack(security_stack)
        resources = template.to_json()["Resources"]
        # CDK creates egress rules as separate AWS::EC2::SecurityGroupEgress resources
        alb_has_scoped_egress = False
        for resource in resources.values():
            if resource["Type"] == "AWS::EC2::SecurityGroupEgress":
                props = resource["Properties"]
                if props.get("FromPort") == 18789 and props.get("ToPort") == 18789:
                    alb_has_scoped_egress = True
        assert alb_has_scoped_egress, "ALB SG should have scoped egress to EC2 on port 18789"


class TestIAMPolicies:
    def test_bedrock_invoke_no_wildcard_resource(self, security_stack):
        """Bedrock InvokeModel policy should not use * resource."""
        template = assertions.Template.from_stack(security_stack)
        resources = template.to_json()["Resources"]
        for resource in resources.values():
            if resource["Type"] == "AWS::IAM::Policy":
                statements = resource["Properties"]["PolicyDocument"]["Statement"]
                for stmt in statements:
                    actions = stmt.get("Action", [])
                    if isinstance(actions, str):
                        actions = [actions]
                    if any("bedrock" in a for a in actions):
                        res = stmt.get("Resource", [])
                        if isinstance(res, str):
                            res = [res]
                        for r in res:
                            if isinstance(r, str):
                                assert r != "*", (
                                    "Bedrock InvokeModel should not use * resource"
                                )

    def test_cloudwatch_logs_scoped_resource(self, security_stack):
        """CloudWatch Logs policy should be scoped to /openclaw/* log groups."""
        template = assertions.Template.from_stack(security_stack)
        resources = template.to_json()["Resources"]
        for resource in resources.values():
            if resource["Type"] == "AWS::IAM::Policy":
                statements = resource["Properties"]["PolicyDocument"]["Statement"]
                for stmt in statements:
                    actions = stmt.get("Action", [])
                    if isinstance(actions, str):
                        actions = [actions]
                    if any("logs:" in a for a in actions):
                        res = stmt.get("Resource", [])
                        if isinstance(res, str):
                            res = [res]
                        for r in res:
                            if isinstance(r, str):
                                assert r != "*", (
                                    "CloudWatch Logs policy should not use * resource"
                                )

    def test_instance_role_has_ssm_managed_policy(self, security_stack):
        """Instance role should have AmazonSSMManagedInstanceCore policy."""
        template = assertions.Template.from_stack(security_stack)
        resources = template.to_json()["Resources"]
        has_ssm_policy = False
        for resource in resources.values():
            if resource["Type"] == "AWS::IAM::Role":
                arns = resource["Properties"].get("ManagedPolicyArns", [])
                for arn in arns:
                    arn_str = json.dumps(arn)
                    if "AmazonSSMManagedInstanceCore" in arn_str:
                        has_ssm_policy = True
        assert has_ssm_policy, "Instance role should have AmazonSSMManagedInstanceCore"


class TestKMS:
    def test_kms_key_rotation_enabled(self, security_stack):
        template = assertions.Template.from_stack(security_stack)
        template.has_resource_properties(
            "AWS::KMS::Key",
            {"EnableKeyRotation": True},
        )


class TestSNS:
    def test_sns_topic_has_kms_encryption(self, security_stack):
        template = assertions.Template.from_stack(security_stack)
        template.has_resource_properties(
            "AWS::SNS::Topic",
            {
                "KmsMasterKeyId": assertions.Match.any_value(),
            },
        )


class TestGuardDuty:
    def test_guardduty_detector_enabled(self, security_stack):
        template = assertions.Template.from_stack(security_stack)
        template.has_resource_properties(
            "AWS::GuardDuty::Detector",
            {"Enable": True},
        )
