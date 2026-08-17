# Quick-start values for a self-contained deployment: TF-created VPC, VPC
# endpoints, TF-built image. Replace every <placeholder>; see
# terraform.tfvars.example for the full annotated reference, incl. deploying
# into an existing VPC and production settings.
#
# Secrets ride the environment, never this file:
#   TF_VAR_db_password, TF_VAR_oidc_client_secret, TF_VAR_dd_api_key

region      = "us-east-1"
env         = "demo"
name_prefix = "ccgw"

# --- Networking: TF-created VPC (2 public subnets / 2 AZs + IGW) ---
create_vpc       = true
assign_public_ip = true # NAT-free egress for the IdP + telemetry legs

# Private AWS-service connectivity (Bedrock/Secrets/ECR/Logs + S3) — sample
# parity. ~$7.3/mo per interface endpoint per AZ; set false for the cheapest demo.
create_vpc_endpoints = true
# Any OTHER in-VPC workload calling those AWS services (bastion, CI) must be
# allowed through the endpoint SG — endpoint private DNS intercepts VPC-wide:
# endpoint_client_sg_ids = ["sg-xxxxxxxx"]

# ALB ingress: empty = whole VPC CIDR (demo). Prod: developer VPN/corp CIDRs.
ingress_cidrs = []

# --- Image: TF-created ECR repo + CodeBuild builder (GPG-verified build) ---
create_ecr       = true
create_codebuild = true
claude_version   = "2.1.229" # keep gateway + developer CLIs on the same pin
image_tag        = "2.1.229" # the buildspec tags by claude_version

# --- RDS ---
db_instance_class = "db.t3.micro"
db_multi_az       = false
# Demo-only relaxation of the prod-safe durability defaults (clean teardown).
# Spend limits are ON in this stack, so in prod Postgres holds durable
# spend/audit/PII — delete these three lines there.
db_deletion_protection   = false
db_backup_retention_days = 1
db_skip_final_snapshot   = true

# --- ECS: 1 replica for the demo (default is 2 for HA) ---
desired_count = 1

# --- OIDC / IdP (external — owned by your identity team) ---
oidc_issuer           = "https://<your-idp-issuer>" # must serve /.well-known/openid-configuration
oidc_client_id        = "<client-id>"
oidc_groups_claim     = "groups" # Cognito: cognito:groups | Entra app roles: roles
oidc_scopes           = ["openid", "profile", "email"] # add offline_access if your IdP supports it
allowed_email_domains = ["<your-email-domain>"]

# --- Gateway app config ---
public_url        = "http://localhost:8090" # overridden by the DNS+TLS block below
session_ttl_hours = 8                       # without offline_access there is no silent refresh
# IdP groups allowed to call the spend-limits admin API with their session token.
# The example policies in templates/gateway.yaml.tftpl use ml-leads / pilot-engineers —
# rename there and here to match your IdP's group names.
admin_groups         = ["ml-leads"]
fail_closed_on_error = false

# --- Telemetry (OTLP/HTTP) ---
otlp_url = "http://localhost:4318" # prod e.g.: https://api.datadoghq.com/api/v2/otlp

# --- DNS + TLS (cert BROUGHT, never issued here; see README) ---
# Testing: ./import-cert.sh <fqdn> prints the cert_arn and the CA to distribute.
# Prod: public DNS-validated ACM cert + your org's existing private zone (zone_id).
cert_arn            = "<acm-cert-arn-for-the-gateway-fqdn>"
create_private_zone = true # self-contained test zone; prod: false + zone_id
zone_name           = "internal.example.com"
gateway_host_label  = "claude-gw" # FQDN = <label>.<zone_name>
