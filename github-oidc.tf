################################################################################
# Variables — customize these for your setup
################################################################################

variable "github_owner" {
  description = "GitHub username or organization name"
  type        = string
  default     = "bruvio" 
}

variable "allowed_repos" {
  description = "List of repos allowed to assume roles. Use '*' for all repos under the owner."
  type        = list(string)
  default     = ["*"] # e.g. ["infra-repo", "app-repo"] to restrict
}

variable "apply_branches" {
  description = "Branches allowed to assume the write (apply) role"
  type        = list(string)
  default     = ["master"]
}

variable "tags" {
  description = "Common tags for all resources"
  type        = map(string)
  default = {
    ManagedBy = "Terraform"
    Purpose   = "GitHub Actions OIDC"
  }
}

################################################################################
# OIDC Identity Provider
#
# This tells AWS to trust JWTs issued by GitHub Actions.
# Only ONE of these is needed per AWS account, regardless of how many repos
# or roles you have.
#
# Customization notes:
#   - url: Always "https://token.actions.githubusercontent.com" for GitHub.
#          For GitHub Enterprise Server, use your GHE domain.
#   - client_id_list: Must be ["sts.amazonaws.com"]. This matches the
#          "aud" claim in the JWT that GitHub sends.
#   - thumbprint_list: AWS requires at least one entry. GitHub's OIDC uses
#          a CDN-backed endpoint, so AWS ignores the thumbprint in practice.
#          The all-f placeholder is the convention.
################################################################################

resource "aws_iam_openid_connect_provider" "github" {
  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = ["ffffffffffffffffffffffffffffffffffffffff"]

  tags = var.tags
}

################################################################################
# Locals — build the trust conditions dynamically
################################################################################

locals {
  # Read-only: any branch, any trigger — safe for PRs and plan
  # Format: "repo:OWNER/REPO:*"
  plan_sub_conditions = [
    for repo in var.allowed_repos :
    "repo:${var.github_owner}/${repo}:*"
  ]

  # Write: only specific branches — used for apply on merge
  # Format: "repo:OWNER/REPO:ref:refs/heads/BRANCH"
  apply_sub_conditions = flatten([
    for repo in var.allowed_repos : [
      for branch in var.apply_branches :
      "repo:${var.github_owner}/${repo}:ref:refs/heads/${branch}"
    ]
  ])
}

################################################################################
# Role 1: Read-Only (terraform plan, validate)
#
# Trust policy: any branch/PR across allowed repos can assume this.
# Permissions: read-only access to AWS resources.
################################################################################

data "aws_iam_policy_document" "plan_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = local.plan_sub_conditions
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "github_plan" {
  name               = "github-actions-plan"
  description        = "Read-only role for GitHub Actions - terraform plan and validate"
  assume_role_policy = data.aws_iam_policy_document.plan_assume.json

  tags = var.tags
}

resource "aws_iam_role_policy_attachment" "plan_readonly" {
  role       = aws_iam_role.github_plan.name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

# Plan also needs to read/write the Terraform state backend
resource "aws_iam_role_policy" "plan_state_access" {
  name = "terraform-state-access"
  role = aws_iam_role.github_plan.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "S3StateAccess"
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:ListBucket",
        ]
        Resource = [
          "arn:aws:s3:::terraform-state-bucket-546123287190",
          "arn:aws:s3:::terraform-state-bucket-546123287190/*",
        ]
      },
      {
        Sid    = "DynamoDBLock"
        Effect = "Allow"
        Action = [
          "dynamodb:GetItem",
          "dynamodb:PutItem",
          "dynamodb:DeleteItem",
        ]
        Resource = "arn:aws:dynamodb:*:*:table/terraform-lock-546123287190"
      }
    ]
  })
}

################################################################################
# Role 2: Write / Deploy (terraform apply)
#
# Trust policy: ONLY the specified branches on allowed repos.
# Permissions: broad write access - scope this down for production.
################################################################################

data "aws_iam_policy_document" "apply_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = local.apply_sub_conditions
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "github_apply" {
  name               = "github-actions-apply"
  description        = "Write role for GitHub Actions - terraform apply on merge to main"
  assume_role_policy = data.aws_iam_policy_document.apply_assume.json

  tags = var.tags
}

# IMPORTANT: Scope this down for production use.
# AdministratorAccess is shown here for portfolio/dev convenience.
# In production, use a custom policy with only the permissions your
# Terraform resources actually need.
resource "aws_iam_role_policy_attachment" "apply_admin" {
  role       = aws_iam_role.github_apply.name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

################################################################################
# Outputs — reference these ARNs in your GitHub workflow
################################################################################

output "oidc_provider_arn" {
  description = "ARN of the GitHub OIDC provider"
  value       = aws_iam_openid_connect_provider.github.arn
}

output "plan_role_arn" {
  description = "ARN of the read-only (plan) role — use in PR workflows"
  value       = aws_iam_role.github_plan.arn
}

output "apply_role_arn" {
  description = "ARN of the write (apply) role — use in merge-to-main workflows"
  value       = aws_iam_role.github_apply.arn
}
