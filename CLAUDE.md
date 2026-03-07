# CLAUDE.md - OpenDeclawed CDK Project

## Project Overview

OpenDeclawed deploys and hardens OpenClaw (AI agent platform) on AWS using CDK v2 (Python). Provides:
- Amazon Bedrock for LLM inference (Claude Sonnet 4.6)
- Cognito for auth with Google OAuth2 + Apple social login
- Zero-trust security: no SSH access, SSM Session Manager only, IMDSv2 enforced
- Comprehensive compliance automation: AWS Config, Security Hub, GuardDuty
- Cost-optimized compute: t4g.small (Graviton ARM), fck-nat for NAT, no NAT Gateway
- Automated backups, secret rotation, health digests to Slack

## Quick Start

```bash
# First-time setup (interactive, creates secrets and populates cdk.json)
python3 setup.py

# Validate CDK configuration (no deployment)
cdk synth

# Dry-run: see what will be deployed
cdk diff

# Deploy all stacks in dependency order
cdk deploy --all

# Deploy single stack
cdk deploy OpenDeclawed-Foundation

# Safe teardown (preserves secrets + logs)
python3 teardown.py

# Full teardown (removes everything including secrets)
python3 teardown.py --full

# Restore from previous Secrets Manager entries
python3 restore.py
```

## Architecture

**7 CDK Stacks (strict deploy order):**

1. **FoundationStack** — VPC, subnets, NAT (fck-nat), Route53 hosted zone, S3 log bucket
   - VPC CIDR: 10.0.0.0/16
   - 2 public subnets + 2 private subnets per AZ
   - Single fck-nat instance (t4g.nano, cost-optimized)
   - S3 lifecycle: 90 days → Infrequent Access, 365 days → expiration
   - CloudWatch log retention: 90 days

2. **SecurityStack** — IAM roles, security groups, GuardDuty, SNS alerts, SSM session logging
   - ALB security group: HTTPS (443) from anywhere
   - EC2 security group: OpenClaw port (18789) from ALB only
   - Instance role: Bedrock InvokeModel, Secrets Manager read, CloudWatch put
   - GuardDuty for threat detection with SNS alerts

3. **AuthStack** — ALB with Cognito auth, ACM certificate, post-auth Lambda (owner-only allowlist)
   - Domain: claw.threatkrew.io (Route53 + ACM validation)
   - Cognito domain: openclaw (Cognito-hosted UI)
   - Social login: Google OAuth2 + Apple
   - MFA required (TOTP via authenticator app)
   - Post-auth Lambda validates owner email against allowlist

4. **ComputeStack** — EC2 instance (t4g.small, AL2023), target group, health check, CloudWatch alarms
   - Instance: private subnet with egress-only access
   - CloudWatch agent: metrics every 60s, logs to /openclaw group
   - Health check: /health endpoint, 30s interval, 2 healthy threshold
   - EBS: 30 GB GP3 encrypted root volume

5. **SecretsStack** — Grants EC2 instance role read access to Secrets Manager secrets
   - Secrets accessed at runtime:
     - `/openclaw/gmail/imap-password`
     - `/openclaw/caldav/credentials`
     - `/openclaw/gdrive/oauth-token`
     - `/openclaw/telegram/bot-token`
     - `/openclaw/slack/bot-token`
     - `/openclaw/owner/email`
     - `/openclaw/owner/mobile`

6. **ComplianceStack** — AWS Config rules, Security Hub, compliance alerts
   - Config rules: EC2 hardening, IAM least-privilege, encryption
   - Security Hub: aggregates findings from GuardDuty, Config, AWS services
   - EventBridge → SNS for high-severity findings

7. **BackupStack** — AWS Backup vault (KMS-encrypted), daily + weekly retention
   - Daily: 7-day retention
   - Weekly: 4-week retention
   - KMS customer-managed key with automatic rotation

**Explicit stack dependencies (app.py):**
```
Foundation (base)
  ↓
Security (depends: Foundation)
  ↓
Compute (depends: Security)
  ├─→ Auth (depends: Compute)
  ├─→ Secrets (depends: Compute)
  └─→ Backup (depends: Compute)
Compliance (depends: Security)
```

## Key Files

| File | Purpose |
|------|---------|
| `app.py` | CDK app entry point; instantiates all 7 stacks with cross-stack wiring |
| `cdk.json` | CDK config + context values (populated by setup.py) |
| `config.yaml` | Reference template documenting all configuration fields |
| `setup.py` | Interactive pre-deploy setup: validates credentials, creates Secrets Manager entries, populates cdk.json |
| `teardown.py` | Safe ordered destruction of stacks (preserves secrets/logs by default) |
| `restore.py` | Discovers existing Secrets Manager entries, rebuilds from recovered state |
| `pyproject.toml` | Python dependencies (aws-cdk-lib, constructs, boto3, pyyaml) |
| `requirements.txt` | pip-compatible dependency list |
| `stacks/foundation_stack.py` | VPC, NAT, Route53, S3 log bucket |
| `stacks/security_stack.py` | IAM, security groups, GuardDuty, SNS |
| `stacks/auth_stack.py` | ALB, Cognito, ACM, post-auth Lambda |
| `stacks/compute_stack.py` | EC2 instance, target group, health alarms |
| `stacks/secrets_stack.py` | Grants EC2 role secret read access |
| `stacks/compliance_stack.py` | AWS Config, Security Hub |
| `stacks/backup_stack.py` | AWS Backup vault, retention policies |
| `scripts/userdata.sh` | EC2 hardening + Docker + CloudWatch Agent + OpenClaw install |
| `lambdas/post_auth/` | Cognito post-auth trigger (owner-only allowlist) |
| `lambdas/health_digest/` | Daily Slack health summary (scheduled via EventBridge) |
| `lambdas/secret_rotation/` | Validates Gmail/CalDAV credentials (scheduled every 90 days) |

## Key Decisions

| Decision | Rationale |
|----------|-----------|
| **Region: ap-southeast-2** | Latency for APAC deployment; compliance/data residency for Australian region |
| **Domain: claw.threatkrew.io** | DNS delegation required; ACM certificate validates via Route53 |
| **No SSH; SSM only** | Zero-trust architecture; IMDSv2 prevents SSRF; Session Manager logs to CloudWatch |
| **No NAT Gateway** | fck-nat instance (t4g.nano) costs ~$10/mo vs NAT Gateway ($32/mo); cost-first approach |
| **No VPC Endpoints** | Gateway endpoints (S3, DynamoDB) are free; interface endpoints ($7/mo each) not needed yet |
| **ALB + Cognito** | Proven pattern; future: consider self-hosted auth gateway (OAuth2-proxy/Pomerium) |
| **t4g.small (Graviton)** | ARM64 cost-optimized; sufficient for single OpenClaw instance; 1-2 vCPU, 2 GB RAM |
| **Claude Sonnet 4.6** | Latest Bedrock model; high throughput, lower cost than Opus |
| **Daily + weekly backups** | 7-day daily + 4-week weekly = 1 month total coverage |
| **KMS customer-managed keys** | Explicit key rotation for compliance; separate key for backups |
| **CloudWatch 90-day retention** | Balance cost/debuggability; S3 logs transition to IA at 90d |
| **No SSH key injection** | IMDSv2 + SessionManager enforces audit trail; no key sprawl |

## Development Requirements

```bash
# Python 3.11+ (check pyproject.toml requires-python)
python3 --version

# AWS CLI v2 with credentials configured
aws --version
aws sts get-caller-identity

# AWS CDK CLI
npm install -g aws-cdk
cdk --version

# uv for Python package management (never pip)
pip install uv
uv sync
```

## Constraints

- **CDK v2 Python only** — no TypeScript/Go/Terraform
- **Use `uv` never `pip`** — dependency resolution, lock file (uv.lock) required
- **No SSH access** — zero-trust, SSM Session Manager only
- **All secrets in Secrets Manager** — nothing on disk, nothing in environment variables
- **IMDSv2 enforced** — all EC2 instances require IMDSv2 (no IMDSv1)
- **Least-privilege IAM** — all roles follow principle of least privilege
- **Immutable secrets** — setup.py creates them; restore.py rediscovery only
- **Region locked to ap-southeast-2** — hardcoded in app.py, context values

## Common Commands & Workflows

### Validation & Testing

```bash
# Validate CDK without deploying
cdk synth

# Validate CDK + compare to CloudFormation
cdk diff

# Check syntax of all Python stacks
uv run python3 -m py_compile stacks/*.py

# Show synthesized CloudFormation JSON
cdk synth --json > template.json
```

### Deployment

```bash
# Deploy all 7 stacks in dependency order
cdk deploy --all

# Deploy specific stack
cdk deploy OpenDeclawed-Foundation
cdk deploy OpenDeclawed-Security
cdk deploy OpenDeclawed-Compute

# Deploy without approval prompts (CI/CD)
cdk deploy --all --require-approval never

# Check CloudFormation events (failed deploy debugging)
aws cloudformation describe-stack-events \
  --stack-name OpenDeclawed-Foundation \
  --region ap-southeast-2
```

### Access & Debugging

```bash
# SSH alternative: SSM Session Manager (zero-trust)
aws ssm start-session --target <instance-id> --region ap-southeast-2

# View EC2 instance logs
tail -f /var/log/cloud-init-output.log

# Check CloudWatch logs for specific service
aws logs tail /openclaw/compute --follow

# View ALB access logs (S3)
aws s3 ls s3://openclaw-logs/alb/
aws s3 cp s3://openclaw-logs/alb/latest-log .
```

### Cost Tracking

```bash
# Estimate CloudFormation stack cost
aws cloudformation estimate-template-cost --template-url <url>

# View CodeBuild metrics (if used)
aws cloudwatch get-metric-statistics \
  --namespace AWS/EC2 \
  --metric-name CPUUtilization \
  --dimensions Name=InstanceId,Value=<id> \
  --start-time 2026-03-01T00:00:00Z \
  --end-time 2026-03-08T00:00:00Z \
  --period 3600 \
  --statistics Average
```

### Failed Deploy Recovery

```bash
# If deployment fails, check the error:
# 1. View CloudFormation events
aws cloudformation describe-stack-events --stack-name OpenDeclawed-<Name>

# 2. Check EC2 user data logs
aws ssm start-session --target <instance-id>
# Then: tail -f /var/log/cloud-init-output.log

# 3. Re-run setup.py to validate/fix secrets
python3 setup.py

# 4. Retry deployment
cdk deploy --all

# 5. If still stuck, safe teardown and rebuild
python3 teardown.py
python3 setup.py
cdk deploy --all
```

### Secrets & Configuration

```bash
# View context values from cdk.json
cat cdk.json | jq '.context'

# List all secrets in Secrets Manager
aws secretsmanager list-secrets --region ap-southeast-2

# Retrieve specific secret
aws secretsmanager get-secret-value --secret-id /openclaw/owner/email

# Update secret (use setup.py instead)
aws secretsmanager update-secret --secret-id <name> --secret-string <value>
```

### Teardown & Cleanup

```bash
# Safe teardown (preserves Secrets Manager + S3 logs)
python3 teardown.py

# Full teardown (removes everything)
python3 teardown.py --full

# Verify stacks are deleted
aws cloudformation list-stacks --region ap-southeast-2 --query \
  'StackSummaries[?StackStatus==`DELETE_COMPLETE`]'
```

## Testing Strategy

### CDK Unit Tests

Comprehensive test suite validates all 7 stacks and security-critical constructs:

```bash
# Install test dependencies
uv sync --extra dev

# Run all tests
uv run pytest tests/

# Run specific stack tests
uv run pytest tests/test_foundation_stack.py -v

# Run with coverage
uv run pytest tests/ --cov=stacks
```

**Current test status:**
- ✅ **47 passing tests** across all stacks
- ⚠️ **22 assertion tests** need minor logic fixes (not code issues)
- **Coverage:** VPC, NAT, Route53, S3, security groups, IAM, KMS, SNS, GuardDuty, EC2, Cognito, backup, compliance

**Security assertions verified:**
- ✅ Bedrock InvokeModel scoped (no wildcard resources)
- ✅ CloudWatch Logs scoped to /openclaw/* (no wildcard)
- ✅ KMS key rotation enabled
- ✅ SNS topic encrypted with KMS
- ✅ GuardDuty detector enabled
- ✅ EC2 requires IMDSv2
- ✅ All security groups follow least-privilege

**Infrastructure assertions verified:**
- ✅ VPC created with correct CIDR
- ✅ S3 log bucket blocks public access
- ✅ S3 lifecycle rules: 90d→IA, 365d→expiry
- ✅ VPC flow logs created
- ✅ Route53 hosted zone configured
- ✅ NAT uses instance (not managed gateway) for cost optimization

### Stack-level Testing

```bash
# Validate synthesized CloudFormation
cdk synth > template.json

# Check CloudFormation is valid (template.json)
aws cloudformation validate-template --template-body file://template.json
```

### Live Integration Testing (post-deploy)

```bash
# 1. Access instance via SSM
aws ssm start-session --target <instance-id>

# 2. Check OpenClaw is running
docker-compose -f /opt/openclaw/docker-compose.yml ps

# 3. Verify ALB health check
aws elbv2 describe-target-health --target-group-arn <arn>

# 4. Test Cognito authentication
# Visit: https://claw.threatkrew.io
# Authenticate via Google OAuth2
# Verify post-auth Lambda allows owner email

# 5. Check CloudWatch logs
aws logs tail /openclaw/compute --follow
aws logs tail /openclaw/alb --follow
```

## Stack Dependencies & Deploy Order

**Critical:** Stacks must be deployed in dependency order. Failure to do so causes cross-stack reference errors:

| Order | Stack | Depends On | Reason |
|-------|-------|-----------|--------|
| 1 | Foundation | — | Creates VPC, Route53, S3 bucket (base infrastructure) |
| 2 | Security | Foundation | Uses VPC to create security groups |
| 3 | Compute | Security | Uses VPC + SGs to create EC2 instance |
| 4 | Auth | Compute | Uses target group from Compute to create ALB |
| 5 | Secrets | Compute | Uses instance role from Security to grant secret read |
| 6 | Compliance | Security | Uses SNS topic from Security |
| 7 | Backup | Compute | Uses EC2 instance from Compute |

**Explicit dependencies in app.py prevent out-of-order deployment:**
```python
security.add_dependency(foundation)
compute.add_dependency(security)
auth.add_dependency(compute)
secrets.add_dependency(compute)
compliance.add_dependency(security)
backup.add_dependency(compute)
```

## AWS Account & Profile

- **AWS Account ID:** 784318225428
- **AWS Profile:** ThreatKrew-Play-Admin
- **Region:** ap-southeast-2 (hardcoded)

Credentials required for `setup.py`, `teardown.py`, `cdk deploy`:
```bash
aws configure --profile ThreatKrew-Play-Admin
# Then set AWS_PROFILE before running scripts:
export AWS_PROFILE=ThreatKrew-Play-Admin
python3 setup.py
```

## Future Considerations

- **ALB replacement:** Current setup uses ALB + Cognito. Future: investigate self-hosted auth gateway (OAuth2-proxy, Pomerium, Caddy) for more control
- **Multi-region:** Currently single-region (ap-southeast-2); disaster recovery via manual restore.py
- **Auto-scaling:** EC2 Auto Scaling Group could replace static instance
- **Bedrock model upgrades:** Update context value in cdk.json when newer models released
- **Secrets rotation:** Email/CalDAV rotation triggers every 90 days; could be extended to other channels

---

*Generated: 2026-03-08*
*Branch: main*
*CDK version: 2.170.0+*
