# ECR repo + optional CodeBuild builder.
#
# Two independent toggles let this SAME config be a superset of both orderings:
#
#   create_ecr        create_codebuild   Scenario
#   ---------------   ----------------   -----------------------------------------
#   true              true               Demo/greenfield: TF makes the repo AND a
#                                         CodeBuild builder (no local Docker needed).
#   true              false              TF makes the repo; an external CI (GitHub
#                                         Actions) builds & pushes to it.
#   false             false              Prod: repo ALREADY EXISTS + your own CI
#                                         pipeline builds & pushes. TF just LOOKS UP
#                                         the repo (data source) and consumes the URL.
#
# Either way, `repository_url` is the single output the compute module consumes —
# it never knows or cares whether the repo was created or looked up.
#
# Terraform NEVER builds the image or blocks `apply` on a build.
variable "name_prefix" { type = string }
variable "region" { type = string }
variable "claude_version" { type = string }

variable "create_ecr" {
  description = "true = TF creates the ECR repo; false = look up an existing, externally-owned repo."
  type        = bool
  default     = true
}

variable "create_codebuild" {
  description = "true = TF creates a demo CodeBuild builder; false = an external pipeline (GitHub Actions) builds the image."
  type        = bool
  default     = true
}

variable "ecr_repo_name" {
  description = "Repo name. When create_ecr=false this must match the EXISTING repo's name."
  type        = string
  default     = ""
}

data "aws_caller_identity" "me" {}

locals {
  repo_name = var.ecr_repo_name != "" ? var.ecr_repo_name : "${var.name_prefix}-gateway"
}

# --- ECR repo: created OR looked up -----------------------------------------
resource "aws_ecr_repository" "this" {
  count                = var.create_ecr ? 1 : 0
  name                 = local.repo_name
  image_tag_mutability = "IMMUTABLE" # SHA-tagged images; prevents tag reuse
  force_delete         = true        # demo convenience; drop for prod

  image_scanning_configuration {
    scan_on_push = true
  }
}

data "aws_ecr_repository" "existing" {
  count = var.create_ecr ? 0 : 1
  name  = local.repo_name
}

locals {
  # Single source of truth for downstream, regardless of create-vs-lookup.
  repository_url = var.create_ecr ? aws_ecr_repository.this[0].repository_url : data.aws_ecr_repository.existing[0].repository_url
}

# --- CodeBuild builder (demo only) ------------------------------------------
resource "aws_iam_role" "codebuild" {
  count = var.create_codebuild ? 1 : 0
  name  = "${var.name_prefix}-codebuild"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "codebuild.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "codebuild" {
  count = var.create_codebuild ? 1 : 0
  name  = "${var.name_prefix}-cb"
  role  = aws_iam_role.codebuild[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "ecr:GetAuthorizationToken", "ecr:BatchCheckLayerAvailability",
          "ecr:InitiateLayerUpload", "ecr:UploadLayerPart", "ecr:CompleteLayerUpload",
          "ecr:PutImage", "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer",
          "ecr:DescribeImages" # buildspec's skip-if-tag-exists check
        ]
        Resource = "*"
      }
    ]
  })
}

resource "aws_codebuild_project" "this" {
  count        = var.create_codebuild ? 1 : 0
  name         = "${var.name_prefix}-gateway-builder"
  service_role = aws_iam_role.codebuild[0].arn

  artifacts { type = "NO_ARTIFACTS" }

  environment {
    compute_type    = "BUILD_GENERAL1_SMALL"
    image           = "aws/codebuild/amazonlinux2-x86_64-standard:5.0"
    type            = "LINUX_CONTAINER"
    privileged_mode = true # needed to run docker build

    environment_variable {
      name  = "ECR_URI"
      value = local.repository_url
    }
    environment_variable {
      name  = "CLAUDE_VERSION"
      value = var.claude_version
    }
    environment_variable {
      name  = "AWS_ACCOUNT_ID"
      value = data.aws_caller_identity.me.account_id
    }
  }

  # NO_SOURCE: buildspec.yml is self-contained — it GPG-verifies the pinned
  # binary against the release's signed manifest and generates its own
  # Dockerfile. A real CI (GitHub Actions) should replicate the verify block
  # and tag by git SHA.
  source {
    type      = "NO_SOURCE"
    buildspec = file("${path.module}/buildspec.yml")
  }
}

output "repository_url" { value = local.repository_url }
output "codebuild_project" {
  value = var.create_codebuild ? aws_codebuild_project.this[0].name : null
}
