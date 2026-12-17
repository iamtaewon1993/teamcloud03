terraform {
  required_version = ">= 1.4"

  required_providers {
    aws = {
      source = "hashicorp/aws"
    }
    local = {
      source = "hashicorp/local"
    }
  }
}

provider "aws" {
  region = "ap-northeast-2"
}

variable "github_repository" {
  description = "GitHub repository in OWNER/REPO format"
  type        = string
  default     = "iamtaewon1993/teamcloud03"
}

variable "github_owner_id" {
  description = "GitHub repository owner numeric ID (defaults to '*' wildcard)"
  type        = string
  default     = "*"
}

variable "github_repo_id" {
  description = "GitHub repository numeric ID (defaults to '*' wildcard)"
  type        = string
  default     = "*"
}

data "aws_caller_identity" "current" {}

locals {
  github_owner = split("/", var.github_repository)[0]
  github_repo  = split("/", var.github_repository)[1]

  github_oidc_subs = [
    "repo:${local.github_owner}@${var.github_owner_id}/${local.github_repo}@${var.github_repo_id}:*",
    "repo:${local.github_owner}/${local.github_repo}:*",
  ]
}

# GitHub OIDC Provider
resource "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"

  client_id_list = [
    "sts.amazonaws.com"
  ]
}

# IAM Role for Terraform execution
resource "aws_iam_role" "terraform" {
  name = "GitHubActions-Terraform-Role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"

    Statement = [{
      Effect = "Allow"

      Principal = {
        Federated = aws_iam_openid_connect_provider.github.arn
      }

      Action = "sts:AssumeRoleWithWebIdentity"

      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        }
        StringLike = {
          "token.actions.githubusercontent.com:sub" = local.github_oidc_subs
        }
      }
    }]
  })
}

# Attach deployment policy
resource "aws_iam_role_policy_attachment" "terraform" {
  role       = aws_iam_role.terraform.name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

# Generate local AWS configuration file
resource "local_file" "aws_config" {
  filename = "C:/hotel-config/aws-config.json"

  content = jsonencode({
    account_id = data.aws_caller_identity.current.account_id
    role_arn   = aws_iam_role.terraform.arn
    region     = "ap-northeast-2"
  })
}

output "aws_account_id" {
  value = data.aws_caller_identity.current.account_id
}

output "terraform_role_arn" {
  value = aws_iam_role.terraform.arn
}