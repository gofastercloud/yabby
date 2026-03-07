"""AuthStack -- ALB with Cognito authentication, ACM certificate, and target group.

Exports:
    self.alb          -- elbv2.ApplicationLoadBalancer (internet-facing)
    self.target_group -- elbv2.ApplicationTargetGroup  (HTTP, port from context)
    self.user_pool    -- cognito.UserPool               (MFA required, TOTP)
"""

import aws_cdk as cdk
from aws_cdk import (
    Stack,
    Duration,
    aws_certificatemanager as acm,
    aws_cognito as cognito,
    aws_ec2 as ec2,
    aws_elasticloadbalancingv2 as elbv2,
    aws_elasticloadbalancingv2_actions as elbv2_actions,
    aws_lambda as _lambda,
    aws_iam as iam,
    aws_route53 as route53,
    aws_secretsmanager as secretsmanager,
    aws_sns as sns,
)
from constructs import Construct


class AuthStack(Stack):
    """Cognito-backed ALB authentication for OpenDeclawed."""

    def __init__(
        self,
        scope: Construct,
        construct_id: str,
        *,
        vpc: ec2.IVpc,
        alb_sg: ec2.ISecurityGroup,
        hosted_zone: route53.IHostedZone,
        **kwargs,
    ) -> None:
        super().__init__(scope, construct_id, **kwargs)

        # -----------------------------------------------------------------
        # Context values
        # -----------------------------------------------------------------
        domain_fqdn: str = self.node.try_get_context("domain_fqdn")
        cognito_domain_prefix: str = self.node.try_get_context("cognito_domain_prefix")
        google_client_id: str = self.node.try_get_context("google_client_id")
        openclaw_port: int = int(self.node.try_get_context("openclaw_port"))

        # -----------------------------------------------------------------
        # ACM Certificate (DNS-validated via Route 53)
        # -----------------------------------------------------------------
        certificate = acm.Certificate(
            self,
            "Certificate",
            domain_name=domain_fqdn,
            validation=acm.CertificateValidation.from_dns(hosted_zone),
        )

        # -----------------------------------------------------------------
        # SNS Topic -- login alert notifications
        # -----------------------------------------------------------------
        login_alert_topic = sns.Topic(
            self,
            "LoginAlertTopic",
            display_name="OpenDeclawed Unauthorized Login Alerts",
        )

        # -----------------------------------------------------------------
        # Secrets Manager references (pre-existing secrets)
        # -----------------------------------------------------------------
        google_client_secret = secretsmanager.Secret.from_secret_name_v2(
            self, "GoogleClientSecret", "/openclaw/cognito/google-client-secret"
        )
        owner_email_secret = secretsmanager.Secret.from_secret_name_v2(
            self, "OwnerEmailSecret", "/openclaw/owner/email"
        )

        # -----------------------------------------------------------------
        # Cognito User Pool
        # -----------------------------------------------------------------
        self.user_pool = cognito.UserPool(
            self,
            "UserPool",
            user_pool_name="OpenDeclawed-UserPool",
            self_sign_up_enabled=False,
            mfa=cognito.Mfa.REQUIRED,
            mfa_second_factor=cognito.MfaSecondFactor(sms=False, otp=True),
            sign_in_aliases=cognito.SignInAliases(email=True),
            account_recovery=cognito.AccountRecovery.EMAIL_ONLY,
            password_policy=cognito.PasswordPolicy(
                min_length=12,
                require_lowercase=True,
                require_uppercase=True,
                require_digits=True,
                require_symbols=True,
            ),
            removal_policy=cdk.RemovalPolicy.RETAIN,
        )

        # -----------------------------------------------------------------
        # Cognito Domain
        # -----------------------------------------------------------------
        self.user_pool.add_domain(
            "CognitoDomain",
            cognito_domain=cognito.CognitoDomainOptions(
                domain_prefix=cognito_domain_prefix,
            ),
        )

        # -----------------------------------------------------------------
        # Social Identity Providers
        # -----------------------------------------------------------------
        google_provider = cognito.UserPoolIdentityProviderGoogle(
            self,
            "GoogleProvider",
            user_pool=self.user_pool,
            client_id=google_client_id,
            client_secret_value=google_client_secret.secret_value,
            attribute_mapping=cognito.AttributeMapping(
                email=cognito.ProviderAttribute.GOOGLE_EMAIL,
                fullname=cognito.ProviderAttribute.GOOGLE_NAME,
            ),
            scopes=["email", "profile"],
        )

        # -----------------------------------------------------------------
        # User Pool Client
        # -----------------------------------------------------------------
        callback_url = f"https://{domain_fqdn}/oauth2/idpresponse"

        user_pool_client = self.user_pool.add_client(
            "AlbClient",
            generate_secret=True,
            o_auth=cognito.OAuthSettings(
                flows=cognito.OAuthFlows(authorization_code_grant=True),
                scopes=[
                    cognito.OAuthScope.OPENID,
                    cognito.OAuthScope.EMAIL,
                    cognito.OAuthScope.PROFILE,
                ],
                callback_urls=[callback_url],
            ),
            access_token_validity=Duration.hours(1),
            refresh_token_validity=Duration.minutes(1440),
        )

        # L1 escape hatch: set SupportedIdentityProviders
        cfn_client = user_pool_client.node.default_child
        cfn_client.add_property_override(
            "SupportedIdentityProviders",
            ["Google", "COGNITO"],
        )

        # Ensure providers are created before the client references them
        user_pool_client.node.add_dependency(google_provider)

        # -----------------------------------------------------------------
        # Post-Authentication Lambda
        # -----------------------------------------------------------------
        post_auth_fn = _lambda.Function(
            self,
            "PostAuthFunction",
            runtime=_lambda.Runtime.PYTHON_3_12,
            handler="index.handler",
            code=_lambda.Code.from_asset("lambdas/post_auth"),
            environment={
                "OWNER_EMAIL_SECRET": "/openclaw/owner/email",
                "SNS_TOPIC_ARN": login_alert_topic.topic_arn,
            },
            timeout=Duration.seconds(10),
            memory_size=128,
        )

        owner_email_secret.grant_read(post_auth_fn)
        login_alert_topic.grant_publish(post_auth_fn)

        self.user_pool.add_trigger(
            cognito.UserPoolOperation.POST_AUTHENTICATION, post_auth_fn
        )

        # -----------------------------------------------------------------
        # Application Load Balancer
        # -----------------------------------------------------------------
        self.alb = elbv2.ApplicationLoadBalancer(
            self,
            "Alb",
            vpc=vpc,
            internet_facing=True,
            security_group=alb_sg,
            vpc_subnets=ec2.SubnetSelection(subnet_type=ec2.SubnetType.PUBLIC),
        )

        # -----------------------------------------------------------------
        # Target Group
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
                interval=Duration.seconds(30),
                timeout=Duration.seconds(5),
            ),
        )

        # -----------------------------------------------------------------
        # Listeners
        # -----------------------------------------------------------------
        # HTTP -> HTTPS redirect
        self.alb.add_listener(
            "HttpListener",
            port=80,
            default_action=elbv2.ListenerAction.redirect(
                port="443",
                protocol="HTTPS",
                permanent=True,
            ),
        )

        # HTTPS listener with Cognito authentication
        https_listener = self.alb.add_listener(
            "HttpsListener",
            port=443,
            certificates=[certificate],
            default_action=elbv2_actions.AuthenticateCognitoAction(
                next=elbv2.ListenerAction.forward([self.target_group]),
                user_pool=self.user_pool,
                user_pool_client=user_pool_client,
                user_pool_domain=self.user_pool.node.find_child("CognitoDomain"),
            ),
        )

        # -----------------------------------------------------------------
        # Tags
        # -----------------------------------------------------------------
        cdk.Tags.of(self).add("Project", "OpenDeclawed")
        cdk.Tags.of(self).add("Stack", "Auth")
