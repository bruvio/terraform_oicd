################################################################################
# GitLab OIDC Federation with AWS
#
# DIFFERENCES FROM GITHUB OIDC:
#   - Provider URL: https://gitlab.com (not token.actions.githubusercontent.com)
#   - Audience:     https://gitlab.com (not sts.amazonaws.com)
#   - Sub format:   project_path:GROUP/PROJECT:ref_type:branch:ref:BRANCH
#                   (GitHub uses repo:OWNER/REPO:ref:refs/heads/BRANCH)
#   - Pipeline side: GitLab injects the JWT via id_tokens, you exchange it
#                    manually with aws sts assume-role-with-web-identity
#                   (GitHub's configure-aws-credentials action does this for you)
################################################################################

# ─────────────────────────────────────────────────────────────────────────────
# Variables
# ─────────────────────────────────────────────────────────────────────────────

variable "gitlab_url" {
  description = "GitLab instance URL. Use https://gitlab.com for SaaS."
  type        = string
  default     = "https://gitlab.com"
}

variable "gitlab_group" {
  description = "Your GitLab username or group path (e.g., 'bruvio')"
  type        = string
  default     = "bruvio" # <-- change to your GitLab username
}

variable "allowed_projects" {
  description = "List of project names allowed to assume roles. Use '*' for all projects under the group."
  type        = list(string)
  default     = ["*"] # e.g., ["infra-repo", "app-repo"]
}

variable "apply_branches" {
  description = "Branches allowed to assume the write (apply) role"
  type        = list(string)
  default     = ["main"]
}

variable "tags" {
  description = "Common tags for all resources"
  type        = map(string)
  default = {
    ManagedBy = "Terraform"
    Purpose   = "GitLab OIDC"
  }
}

# ─────────────────────────────────────────────────────────────────────────────
# OIDC Identity Provider
#
# One per AWS account. Tells AWS to trust JWTs signed by GitLab.
#
# KEY DIFFERENCE FROM GITHUB:
#   - The audience (client_id) is "https://gitlab.com", not "sts.amazonaws.com"
#   - The thumbprint_list is still the all-f placeholder — AWS fetches
#     the real cert chain at validation time for well-known providers
# ─────────────────────────────────────────────────────────────────────────────

resource "aws_iam_openid_connect_provider" "gitlab" {
  url             = var.gitlab_url
  client_id_list  = [var.gitlab_url]  # must match the "aud" in your pipeline's id_tokens
  thumbprint_list = ["ffffffffffffffffffffffffffffffffffffffff"]

  tags = var.tags
}

# ─────────────────────────────────────────────────────────────────────────────
# Locals — build trust conditions
#
# GitLab's "sub" claim format:
#   project_path:<group>/<project>:ref_type:branch:ref:<branch>
#
# Examples:
#   project_path:bruvio/infra-repo:ref_type:branch:ref:main
#   project_path:bruvio/app-repo:ref_type:branch:ref:feature/x
#
# Wildcards work with StringLike:
#   project_path:bruvio/*:*          → any project, any branch
#   project_path:bruvio/infra-repo:* → specific project, any branch
# ─────────────────────────────────────────────────────────────────────────────

locals {
  # Strip protocol for condition keys — AWS uses "gitlab.com:sub", not "https://gitlab.com:sub"
  gitlab_host = replace(var.gitlab_url, "https://", "")

  # Read-only (plan): any branch across allowed projects
  plan_sub_conditions = [
    for project in var.allowed_projects :
    "project_path:${var.gitlab_group}/${project}:*"
  ]

  # Write (apply): only specified branches
  apply_sub_conditions = flatten([
    for project in var.allowed_projects : [
      for branch in var.apply_branches :
      "project_path:${var.gitlab_group}/${project}:ref_type:branch:ref:${branch}"
    ]
  ])
}

# ─────────────────────────────────────────────────────────────────────────────
# Role 1: Read-Only (terraform plan, validate)
# ─────────────────────────────────────────────────────────────────────────────

data "aws_iam_policy_document" "plan_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.gitlab.arn]
    }

    condition {
      test     = "StringLike"
      variable = "${local.gitlab_host}:sub"
      values   = local.plan_sub_conditions
    }

    condition {
      test     = "StringEquals"
      variable = "${local.gitlab_host}:aud"
      values   = [var.gitlab_url]
    }
  }
}

resource "aws_iam_role" "gitlab_plan" {
  name               = "gitlab-actions-plan"
  description        = "Read-only role for GitLab CI — terraform plan and validate"
  assume_role_policy = data.aws_iam_policy_document.plan_assume.json
  tags               = var.tags
}

resource "aws_iam_role_policy_attachment" "plan_readonly" {
  role       = aws_iam_role.gitlab_plan.name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

resource "aws_iam_role_policy" "plan_state_access" {
  name = "terraform-state-access"
  role = aws_iam_role.gitlab_plan.id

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
          "arn:aws:s3:::${var.gitlab_group}-terraform-state",
          "arn:aws:s3:::${var.gitlab_group}-terraform-state/*",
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
        Resource = "arn:aws:dynamodb:*:*:table/terraform-locks"
      }
    ]
  })
}

# ─────────────────────────────────────────────────────────────────────────────
# Role 2: Write / Deploy (terraform apply)
# ─────────────────────────────────────────────────────────────────────────────

data "aws_iam_policy_document" "apply_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.gitlab.arn]
    }

    condition {
      test     = "StringLike"
      variable = "${local.gitlab_host}:sub"
      values   = local.apply_sub_conditions
    }

    condition {
      test     = "StringEquals"
      variable = "${local.gitlab_host}:aud"
      values   = [var.gitlab_url]
    }
  }
}

resource "aws_iam_role" "gitlab_apply" {
  name               = "gitlab-actions-apply"
  description        = "Write role for GitLab CI — terraform apply on merge to main"
  assume_role_policy = data.aws_iam_policy_document.apply_assume.json
  tags               = var.tags
}

resource "aws_iam_role_policy_attachment" "apply_admin" {
  role       = aws_iam_role.gitlab_apply.name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess" # scope down for production
}

# ─────────────────────────────────────────────────────────────────────────────
# Outputs
# ─────────────────────────────────────────────────────────────────────────────

output "oidc_provider_arn" {
  description = "ARN of the GitLab OIDC provider"
  value       = aws_iam_openid_connect_provider.gitlab.arn
}

output "plan_role_arn" {
  description = "ARN of the read-only (plan) role"
  value       = aws_iam_role.gitlab_plan.arn
}

output "apply_role_arn" {
  description = "ARN of the write (apply) role"
  value       = aws_iam_role.gitlab_apply.arn
}
