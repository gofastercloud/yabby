"""Tests for AuthStack."""

import json

import aws_cdk.assertions as assertions

from tests.conftest import get_template


class TestAuthSnapshot:
    def test_snapshot(self, auth_stack, snapshot):
        template = get_template(auth_stack)
        snapshot.assert_match(
            json.dumps(template, indent=2, sort_keys=True),
            "auth_stack.json",
        )


class TestAuthAssertions:
    def test_alb_created(self, auth_stack):
        template = assertions.Template.from_stack(auth_stack)
        template.resource_count_is(
            "AWS::ElasticLoadBalancingV2::LoadBalancer", 1
        )

    def test_alb_is_internet_facing(self, auth_stack):
        template = assertions.Template.from_stack(auth_stack)
        template.has_resource_properties(
            "AWS::ElasticLoadBalancingV2::LoadBalancer",
            {"Scheme": "internet-facing"},
        )

    def test_https_listener_on_443(self, auth_stack):
        template = assertions.Template.from_stack(auth_stack)
        template.has_resource_properties(
            "AWS::ElasticLoadBalancingV2::Listener",
            {"Port": 443, "Protocol": "HTTPS"},
        )

    def test_http_listener_redirects_to_https(self, auth_stack):
        template = assertions.Template.from_stack(auth_stack)
        template.has_resource_properties(
            "AWS::ElasticLoadBalancingV2::Listener",
            {
                "Port": 80,
                "DefaultActions": assertions.Match.array_with([
                    assertions.Match.object_like({
                        "Type": "redirect",
                        "RedirectConfig": assertions.Match.object_like({
                            "Protocol": "HTTPS",
                            "StatusCode": "HTTP_301",
                        }),
                    }),
                ]),
            },
        )

    def test_cognito_user_pool_mfa_required(self, auth_stack):
        template = assertions.Template.from_stack(auth_stack)
        template.has_resource_properties(
            "AWS::Cognito::UserPool",
            {"MfaConfiguration": "ON"},
        )

    def test_cognito_self_signup_disabled(self, auth_stack):
        template = assertions.Template.from_stack(auth_stack)
        template.has_resource_properties(
            "AWS::Cognito::UserPool",
            {
                "AdminCreateUserConfig": assertions.Match.object_like({
                    "AllowAdminCreateUserOnly": True,
                }),
            },
        )

    def test_cognito_password_policy_strong(self, auth_stack):
        template = assertions.Template.from_stack(auth_stack)
        template.has_resource_properties(
            "AWS::Cognito::UserPool",
            {
                "Policies": assertions.Match.object_like({
                    "PasswordPolicy": assertions.Match.object_like({
                        "MinimumLength": 12,
                        "RequireLowercase": True,
                        "RequireUppercase": True,
                        "RequireNumbers": True,
                        "RequireSymbols": True,
                    }),
                }),
            },
        )

    def test_post_auth_lambda_exists(self, auth_stack):
        template = assertions.Template.from_stack(auth_stack)
        template.has_resource_properties(
            "AWS::Lambda::Function",
            {
                "Runtime": "python3.12",
                "Handler": "index.handler",
                "MemorySize": 128,
            },
        )

    def test_post_auth_lambda_has_log_retention(self, auth_stack):
        """Lambda log group should have retention set (not infinite)."""
        template = assertions.Template.from_stack(auth_stack)
        # The log_retention property on Lambda creates a Custom::LogRetention resource
        resources = template.to_json()["Resources"]
        has_log_retention = any(
            r["Type"] == "Custom::LogRetention"
            for r in resources.values()
        )
        assert has_log_retention, "Lambda should have log retention configured"

    def test_login_alert_sns_has_kms(self, auth_stack):
        template = assertions.Template.from_stack(auth_stack)
        template.has_resource_properties(
            "AWS::SNS::Topic",
            {
                "KmsMasterKeyId": assertions.Match.any_value(),
            },
        )

    def test_acm_certificate_created(self, auth_stack):
        template = assertions.Template.from_stack(auth_stack)
        template.has_resource_properties(
            "AWS::CertificateManager::Certificate",
            {"DomainName": "claw.example.com"},
        )
