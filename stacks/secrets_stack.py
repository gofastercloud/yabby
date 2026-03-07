"""SecretsStack -- Grants the EC2 instance role read access to OpenClaw secrets.

Also adds belt-and-suspenders Bedrock InvokeModel permission.
No exports.
"""

import aws_cdk as cdk
from aws_cdk import (
    Stack,
    aws_iam as iam,
    aws_secretsmanager as secretsmanager,
)
from constructs import Construct


class SecretsStack(Stack):
    """Grant the compute instance role access to all OpenClaw secrets and Bedrock."""

    # All secret paths the OpenClaw agent requires at runtime.
    SECRET_NAMES: list[str] = [
        "/openclaw/gmail/imap-password",
        "/openclaw/caldav/credentials",
        "/openclaw/gdrive/oauth-token",
        "/openclaw/telegram/bot-token",
        "/openclaw/slack/bot-token",
        "/openclaw/owner/email",
        "/openclaw/owner/mobile",
    ]

    def __init__(
        self,
        scope: Construct,
        construct_id: str,
        *,
        instance_role: iam.IRole,
        **kwargs,
    ) -> None:
        super().__init__(scope, construct_id, **kwargs)

        # -----------------------------------------------------------------
        # Grant read access to each secret
        # -----------------------------------------------------------------
        for secret_name in self.SECRET_NAMES:
            # Build a stable logical ID from the secret path
            logical_id = "Secret" + "".join(
                part.capitalize()
                for part in secret_name.strip("/").split("/")
            )

            secret = secretsmanager.Secret.from_secret_name_v2(
                self,
                logical_id,
                secret_name,
            )
            secret.grant_read(instance_role)

        # -----------------------------------------------------------------
        # Belt-and-suspenders: ensure Bedrock InvokeModel is granted
        # -----------------------------------------------------------------
        instance_role.add_to_policy(
            iam.PolicyStatement(
                sid="BedrockInvokeModel",
                effect=iam.Effect.ALLOW,
                actions=["bedrock:InvokeModel"],
                resources=[
                    f"arn:aws:bedrock:{self.region}::foundation-model/*",
                ],
            )
        )

        # -----------------------------------------------------------------
        # Tags
        # -----------------------------------------------------------------
        cdk.Tags.of(self).add("Project", "OpenDeclawed")
        cdk.Tags.of(self).add("Stack", "Secrets")
