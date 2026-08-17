# VPC endpoints (AWS-sample parity): interface endpoints + an S3 gateway
# endpoint so the gateway's AWS-service traffic — Bedrock inference, secret
# resolution, ECR image pulls, CloudWatch Logs — rides the AWS backbone and
# never touches the internet. Mirrors the sample's set MINUS CloudWatch
# Monitoring (that one exists for its ADOT sidecar; this stack relays OTLP to
# DataDog instead — add "monitoring" to local.interface_services if a sidecar
# is ever added).
#
# What endpoints do NOT cover (still needs NAT or public-IP egress, same as
# the sample, which keeps one NAT gateway for exactly this):
#   - the OIDC IdP leg (Okta/Entra/Cognito discovery, JWKS, token, userinfo)
#   - the DataDog OTLP relay target
#   - ssmmessages for ECS Exec (demo verification only; not in the sample)
#
# Caveats (why this is a toggle, default OFF in the root):
#   - AWS allows ONE private-DNS-enabled interface endpoint per service per
#     VPC — creating these in a VPC that already has them FAILS the apply.
#     That's the reuse-an-existing-VPC case (the sample's createVpcEndpoints
#     =false); check the target VPC first.
#   - Cost: interface endpoints bill per AZ-hour (~$7.3/mo per endpoint per
#     AZ) — 5 endpoints x 2 AZs ~= $73/mo, more than the rest of the demo
#     stack. The S3 gateway endpoint is free.
variable "name_prefix" { type = string }
variable "region" { type = string }
variable "vpc_id" { type = string }
variable "subnet_ids" {
  description = "Subnets for the interface-endpoint ENIs (one per AZ) — the task subnets."
  type        = list(string)
}
variable "task_sg_id" {
  description = "Gateway task SG; the endpoint SG admits 443 from it only."
  type        = string
}
variable "extra_client_sg_ids" {
  description = "Additional SGs allowed to use the interface endpoints. With private DNS on, the endpoints intercept the AWS service hostnames for the WHOLE VPC — any other in-VPC workload (bastion, demo client, CI runner) calling these services must be listed here or its calls hang at the endpoint SG."
  type        = list(string)
  default     = []
}
variable "route_table_ids" {
  description = "Route tables to associate the S3 gateway endpoint with. Empty = every route table in the VPC (safe default; covers main-RT-only subnets like the default VPC's)."
  type        = list(string)
  default     = []
}

# Subnets with no explicit route-table association (e.g. default-VPC subnets)
# can't be resolved per-subnet, so fall back to ALL the VPC's route tables —
# associating the S3 gateway endpoint broadly is standard and harmless.
data "aws_route_tables" "vpc" {
  count  = length(var.route_table_ids) == 0 ? 1 : 0
  vpc_id = var.vpc_id
}

locals {
  s3_route_table_ids = length(var.route_table_ids) > 0 ? var.route_table_ids : data.aws_route_tables.vpc[0].ids

  # The AWS services the gateway task actually talks to:
  #   bedrock-runtime  inference (auth: {} via the task role)
  #   secretsmanager   ECS agent resolves the task's secrets: entries
  #   ecr.api/ecr.dkr  image pull (layers themselves come from S3)
  #   logs             awslogs driver
  interface_services = ["bedrock-runtime", "secretsmanager", "ecr.api", "ecr.dkr", "logs"]
}

resource "aws_security_group" "vpce" {
  name        = "${var.name_prefix}-vpce"
  description = "VPC interface endpoints: 443 from the gateway task SG only"
  vpc_id      = var.vpc_id

  ingress {
    description     = "HTTPS from gateway tasks"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    security_groups = concat([var.task_sg_id], var.extra_client_sg_ids)
  }
}

resource "aws_vpc_endpoint" "interface" {
  for_each            = toset(local.interface_services)
  vpc_id              = var.vpc_id
  service_name        = "com.amazonaws.${var.region}.${each.value}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = var.subnet_ids
  security_group_ids  = [aws_security_group.vpce.id]
  private_dns_enabled = true # the SDKs' default hostnames resolve to the endpoint ENIs

  tags = { Name = "${var.name_prefix}-${each.value}" }
}

# ECR stores image layers in S3; a (free) gateway endpoint keeps the pulls private.
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = var.vpc_id
  service_name      = "com.amazonaws.${var.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = local.s3_route_table_ids

  tags = { Name = "${var.name_prefix}-s3" }
}

output "endpoint_ids" {
  value = { for k, ep in aws_vpc_endpoint.interface : k => ep.id }
}
output "s3_endpoint_id" { value = aws_vpc_endpoint.s3.id }
