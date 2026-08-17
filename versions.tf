terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.60"
    }
  }

  # Remote state — fill in a pre-existing bucket + lock table, then `terraform init`.
  # Commented so the module also works with local state for a quick spin-up.
  # backend "s3" {
  #   bucket         = "<org>-tfstate-<account-id>"
  #   key            = "claude-gateway/terraform.tfstate"
  #   region         = "us-east-1"
  #   dynamodb_table = "<org>-tf-locks"
  #   encrypt        = true
  # }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = "claude-apps-gateway"
      ManagedBy = "terraform"
      Env       = var.env
    }
  }
}
