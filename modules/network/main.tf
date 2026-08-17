# Three security groups mirroring the live stack:
#   alb  -> ingress 80/443 from ingress_cidrs (fallback: the VPC CIDR), egress to task:8090
#   task -> ingress 8090 from alb only, egress anywhere (Bedrock/OIDC/ECR/logs)
#   rds  -> ingress 5432 from task only
variable "name_prefix" { type = string }
variable "vpc_id" { type = string }

variable "ingress_cidrs" {
  description = "Client CIDRs allowed to reach the ALB (VPN/corp developer ranges — the AWS sample's ingressCidr). Empty = fall back to the whole VPC CIDR (demo)."
  type        = list(string)
  default     = []
}

data "aws_vpc" "this" {
  id = var.vpc_id
}

locals {
  alb_ingress_cidrs = length(var.ingress_cidrs) > 0 ? var.ingress_cidrs : [data.aws_vpc.this.cidr_block]
}

resource "aws_security_group" "alb" {
  name        = "${var.name_prefix}-alb"
  description = "internal ALB for the gateway"
  vpc_id      = var.vpc_id

  ingress {
    description = "HTTP (redirects to 443) from developer CIDRs"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = local.alb_ingress_cidrs
  }

  ingress {
    description = "HTTPS from developer CIDRs"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = local.alb_ingress_cidrs
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "task" {
  name        = "${var.name_prefix}-task"
  description = "gateway Fargate task"
  vpc_id      = var.vpc_id

  ingress {
    description     = "gateway port from ALB only"
    from_port       = 8090
    to_port         = 8090
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
  }

  egress {
    description = "outbound to Bedrock/OIDC/ECR/logs"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "rds" {
  name        = "${var.name_prefix}-rds"
  description = "gateway Postgres"
  vpc_id      = var.vpc_id

  ingress {
    description     = "postgres from task only"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.task.id]
  }
}

output "alb_sg_id" { value = aws_security_group.alb.id }
output "task_sg_id" { value = aws_security_group.task.id }
output "rds_sg_id" { value = aws_security_group.rds.id }
