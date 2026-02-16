# OIDC Authentication for CI/CD Pipelines with AWS

## Overview

This repository sets up **OpenID Connect (OIDC) federation** between CI/CD providers (GitHub Actions or GitLab CI) and AWS, enabling **credential-less authentication** for infrastructure pipelines. Instead of storing long-lived AWS access keys as CI/CD secrets, pipelines request short-lived tokens via OIDC, which AWS STS exchanges for temporary credentials.

## Why OIDC?

Traditional CI/CD-to-AWS authentication uses static IAM access keys stored as pipeline secrets. This approach has significant drawbacks:

- **Security risk**: Long-lived credentials can be leaked or stolen
- **Rotation burden**: Keys must be manually rotated periodically
- **Blast radius**: A compromised key grants access until revoked

OIDC eliminates these issues:

- **No stored secrets**: The CI/CD provider signs a JWT token proving the pipeline's identity
- **Short-lived credentials**: AWS STS issues temporary credentials (default 1 hour)
- **Fine-grained trust**: IAM role trust policies control which repos, branches, and triggers can assume each role

## Architecture

```
CI/CD Pipeline (GitHub Actions / GitLab CI)
    |
    | 1. Request OIDC token from provider
    v
OIDC Provider (token.actions.githubusercontent.com / gitlab.com)
    |
    | 2. Signed JWT with claims (repo, branch, trigger type)
    v
AWS STS (AssumeRoleWithWebIdentity)
    |
    | 3. Validate JWT signature + trust policy conditions
    | 4. Issue temporary AWS credentials
    v
AWS Resources (S3, DynamoDB, IAM, etc.)
```

## Two-Role Model

The setup creates two IAM roles with different permission levels:

### Plan Role (read-only)

- **Name**: `github-actions-plan` / `gitlab-actions-plan`
- **Trust**: Any branch, any trigger (PRs, pushes, manual)
- **Permissions**:
  - `ReadOnlyAccess` (AWS managed policy)
  - S3 `GetObject` + `ListBucket` on the Terraform state bucket
  - DynamoDB `GetItem`, `PutItem`, `DeleteItem` on the lock table
- **Use case**: `terraform plan`, `terraform validate`, PR checks

### Apply Role (write access)

- **Name**: `github-actions-apply` / `gitlab-actions-apply`
- **Trust**: Only specified branches (e.g., `master`)
- **Permissions**: `AdministratorAccess` (should be scoped down for production)
- **Use case**: `terraform apply` on merge to main branch

This separation ensures that pull requests and feature branches can run plans safely, while only merged code on protected branches can modify infrastructure.

## Trust Policy Conditions

### GitHub Actions

The JWT `sub` claim format is:

```
repo:OWNER/REPO:ref:refs/heads/BRANCH
repo:OWNER/REPO:pull_request
```

Trust conditions use `StringLike` with wildcards:

```json
{
  "token.actions.githubusercontent.com:sub": "repo:bruvio/*:*"
}
```

### GitLab CI

The JWT `sub` claim format is:

```
project_path:GROUP/PROJECT:ref_type:branch:ref:BRANCH
```

Trust conditions:

```json
{
  "gitlab.com:sub": "project_path:GROUP/*:*"
}
```

## File Structure

| File | Description |
|------|-------------|
| `github-oidc.tf` | GitHub Actions OIDC provider + IAM roles (active) |
| `files/gitlab-oidc.tf` | GitLab CI OIDC provider + IAM roles (alternative) |
| `files/.gitlab-ci.yml` | GitLab CI pipeline with OIDC authentication |
| `provider.tf` | AWS provider and S3 backend configuration |
| `variables.tf` | Input variables (region, project, contact, env) |
| `datasources.tf` | AWS data sources (region, account ID) |
| `backends/prod.backend` | S3 backend config for production |
| `prod.tfvars` | Production environment variables |

## GitHub Actions Usage

In a GitHub Actions workflow, use the `aws-actions/configure-aws-credentials` action:

```yaml
permissions:
  id-token: write   # Required for OIDC
  contents: read

steps:
  - uses: aws-actions/configure-aws-credentials@v4
    with:
      role-to-assume: arn:aws:iam::ACCOUNT_ID:role/github-actions-plan
      aws-region: eu-west-2

  - run: terraform plan
```

For apply (only on main/master):

```yaml
  - uses: aws-actions/configure-aws-credentials@v4
    with:
      role-to-assume: arn:aws:iam::ACCOUNT_ID:role/github-actions-apply
      aws-region: eu-west-2

  - run: terraform apply -auto-approve
```

## GitLab CI Usage

The GitLab pipeline in `files/.gitlab-ci.yml` manually exchanges the OIDC token:

```yaml
plan:
  id_tokens:
    GITLAB_OIDC_TOKEN:
      aud: https://gitlab.com

  script:
    # Exchange OIDC token for AWS credentials
    - >
      STS=$(aws sts assume-role-with-web-identity
      --role-arn $PLAN_ROLE_ARN
      --role-session-name "GitLabCI-${CI_PROJECT_ID}-${CI_PIPELINE_ID}"
      --web-identity-token $GITLAB_OIDC_TOKEN
      --duration-seconds 3600)
    - export AWS_ACCESS_KEY_ID=$(echo $STS | jq -r '.Credentials.AccessKeyId')
    - export AWS_SECRET_ACCESS_KEY=$(echo $STS | jq -r '.Credentials.SecretAccessKey')
    - export AWS_SESSION_TOKEN=$(echo $STS | jq -r '.Credentials.SessionToken')

    - terraform plan
```

The apply stage runs only on the main branch and requires manual approval.

## Pipeline Stages

### GitLab CI

| Stage | Jobs | Description |
|-------|------|-------------|
| `lint` | `terraform-fmt`, `ruff`, `pytest` | Code quality checks |
| `plan` | `terraform-plan` | Infrastructure plan (MRs + main) |
| `apply` | `terraform-apply` | Infrastructure apply (main only, manual) |

### GitHub Actions

| Workflow | Jobs | Description |
|----------|------|-------------|
| `release.yml` | `terraform-format-check`, `ruff-check`, `release` | Linting + semantic release |
| `build.yml` | Docker build | Container image build |

## Deployment

```bash
# Initialize with backend config
terraform init -backend-config=backends/prod.backend

# Plan
terraform plan -var-file=prod.tfvars -out=prod.tfplan

# Apply
terraform apply prod.tfplan
```

## Outputs

| Output | Description |
|--------|-------------|
| `oidc_provider_arn` | ARN of the OIDC identity provider |
| `plan_role_arn` | ARN of the read-only plan role |
| `apply_role_arn` | ARN of the write-access apply role |

Use these output values as CI/CD variables (`PLAN_ROLE_ARN`, `APPLY_ROLE_ARN`) in your pipeline configuration.
