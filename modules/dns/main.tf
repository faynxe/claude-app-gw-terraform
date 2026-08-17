# Route 53 private zone + gateway A-record (alias -> internal ALB).
#
# Ownership split (mirrors VPC/ECR): the ZONE is org/platform-owned shared
# infra — create_zone=true exists for self-contained testing only; prod passes
# the org's zone_id. The RECORD is app-scoped: it points at an ALB this stack
# creates, so it belongs here and dies with `destroy`.
variable "name_prefix" { type = string }
variable "create_zone" { type = bool }
variable "zone_name" { type = string }
variable "zone_id" {
  type    = string
  default = ""
}
variable "vpc_id" { type = string }
variable "record_fqdn" { type = string }
variable "alb_dns_name" { type = string }
variable "alb_zone_id" { type = string }

resource "aws_route53_zone" "private" {
  count = var.create_zone ? 1 : 0
  name  = var.zone_name

  vpc {
    vpc_id = var.vpc_id
  }

  tags = { Name = "${var.name_prefix}-private-zone" }
}

locals {
  zone_id = var.create_zone ? aws_route53_zone.private[0].zone_id : var.zone_id
}

resource "aws_route53_record" "gateway" {
  zone_id = local.zone_id
  name    = var.record_fqdn
  type    = "A"

  alias {
    name                   = var.alb_dns_name
    zone_id                = var.alb_zone_id
    evaluate_target_health = false
  }
}

output "fqdn" { value = var.record_fqdn }
output "zone_id" { value = local.zone_id }
