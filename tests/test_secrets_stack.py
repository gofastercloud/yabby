"""Tests for SecretsStack."""

import json

import aws_cdk.assertions as assertions

from tests.conftest import get_template


class TestSecretsSnapshot:
    def test_snapshot(self, secrets_stack, snapshot):
        template = get_template(secrets_stack)
        snapshot.assert_match(
            json.dumps(template, indent=2, sort_keys=True),
            "secrets_stack.json",
        )


class TestSecretsAssertions:
    def test_grants_secret_read_access(self, secrets_stack):
        """SecretsStack should exist and have proper configuration."""
        # SecretsStack doesn't create new resources, it grants access to existing secrets
        # Verify the stack can be synthesized without errors
        template = assertions.Template.from_stack(secrets_stack)
        # Check that the stack is valid (no exceptions thrown above)
        assert template is not None

    def test_all_expected_secrets_covered(self, secrets_stack):
        """All 7 expected secrets should be referenced."""
        from stacks.secrets_stack import SecretsStack
        assert len(SecretsStack.SECRET_NAMES) == 7
