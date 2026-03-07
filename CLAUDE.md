# CLAUDE.md

## Project Overview

OpenDeclawed deploys and hardens OpenClaw (AI agent platform) on AWS using CDK v2 (Python). Uses Amazon Bedrock for LLM inference, Cognito for auth (Google + Apple social login), and comprehensive security/compliance automation.

## Common Commands

```bash
# First-time setup (interactive)
python3 setup.py

# Deploy all stacks
cdk deploy --all

# Deploy single stack
cdk deploy OpenDeclawed-Foundation

# Validate
cdk synth

# Teardown (safe, preserves secrets + logs)
python3 teardown.py

# Full teardown (removes everything)
python3 teardown.py --full

# Restore from previous state
python3 restore.py
```

## Architecture

**7 CDK Stacks (deploy order):**
1. FoundationStack — VPC, subnets, VPC endpoints, flow logs, S3 log bucket
2. SecurityStack — IAM roles, SGs, GuardDuty, SNS alerts
3. AuthStack — Cognito (Google + Apple), ALB, ACM cert, post-auth Lambda
4. ComputeStack — EC2 (AL2023), SSM, CloudWatch agent, OpenClaw install
5. SecretsStack — Secrets Manager grants to instance role
6. ComplianceStack — AWS Config rules, Security Hub
7. BackupStack — AWS Backup (daily/weekly), KMS encrypted vault

**Key decisions:**
- Region: ap-southeast-2
- Domain: claw.bordersquirrel.io
- Bedrock model: anthropic.claude-sonnet-4-5-20250929-v1:0
- No SSH — SSM Session Manager only
- All secrets in AWS Secrets Manager

## Key Files

- `app.py` — CDK app entry point with cross-stack wiring
- `cdk.json` — CDK config + context values
- `config.yaml` — Full config template (setup.py reference)
- `setup.py` — Interactive pre-deploy setup (preflight + data collection)
- `teardown.py` — Safe ordered stack destruction
- `restore.py` — Restore from existing secrets + S3 snapshots
- `stacks/` — All 7 CDK stack definitions
- `lambdas/post_auth/` — Cognito auth gate (owner-only allowlist)
- `lambdas/secret_rotation/` — Gmail/CalDAV credential validation rotation
- `lambdas/health_digest/` — Daily Slack health summary
- `scripts/userdata.sh` — EC2 hardening + OpenClaw install

## Constraints

- CDK v2 Python only
- Use `uv` for Python deps, never `pip`
- No SSH / no open inbound ports
- All secrets in Secrets Manager — nothing on disk
- IMDSv2 enforced
- Least-privilege IAM throughout
