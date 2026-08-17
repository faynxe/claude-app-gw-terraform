variable "region" {
  type    = string
  default = "us-east-1"
}

variable "env" {
  type    = string
  default = "demo"
}

variable "name_prefix" {
  description = "Prefix for all resource names."
  type        = string
  default     = "ccgw"
}

# ---------------------------------------------------------------------------
# Networking: create a VPC in-stack (create_vpc=true) or point at your
# organization's existing VPC + subnets for a prod apply.
# ---------------------------------------------------------------------------
variable "create_vpc" {
  description = "true = TF creates a VPC (2 public subnets/2 AZs + IGW), so destroy cleans it up. false = deploy into an existing VPC (set vpc_id/*_subnet_ids)."
  type        = bool
  default     = false
}

variable "vpc_cidr" {
  description = "CIDR for the created VPC (create_vpc=true only)."
  type        = string
  default     = "10.20.0.0/16"
}

variable "vpc_id" {
  description = "Existing VPC to deploy into. Leave empty when create_vpc=true."
  type        = string
  default     = ""
}

variable "task_subnet_ids" {
  description = "Subnets for the Fargate tasks. Ignored when create_vpc=true. Demo shape: PUBLIC subnets + assign_public_ip for NAT-free egress; for prod use PRIVATE subnets behind your NAT."
  type        = list(string)
  default     = []
}

variable "alb_subnet_ids" {
  description = "Subnets for the INTERNAL ALB (>=2 AZs). Ignored when create_vpc=true. Usually the private subnets."
  type        = list(string)
  default     = []
}

variable "assign_public_ip" {
  description = "true = NAT-free egress from public subnets (demo). false = private subnets behind NAT (prod)."
  type        = bool
  default     = true
}

variable "ingress_cidrs" {
  description = "Client CIDRs allowed to reach the internal ALB on 80/443 — the VPN/corp ranges developers connect from (the AWS sample's ingressCidr). Empty = the whole VPC CIDR (demo fallback)."
  type        = list(string)
  default     = []
}

variable "endpoint_client_sg_ids" {
  description = "Extra SGs (besides the gateway task SG) allowed through the interface-endpoint SG — needed by any other in-VPC workload calling the endpointed AWS services, since private DNS intercepts those hostnames VPC-wide."
  type        = list(string)
  default     = []
}

variable "create_vpc_endpoints" {
  description = "Create interface endpoints (Bedrock runtime, Secrets Manager, ECR api+dkr, CW Logs) + a free S3 gateway endpoint so AWS-service traffic never touches the internet (AWS-sample parity). Default false: interface endpoints cost ~$7.3/mo/AZ each (~$73/mo at 2 AZs), and a reused VPC that ALREADY has a private-DNS endpoint for any of these services fails the apply (one per service per VPC). The IdP leg and DataDog OTLP still need NAT or public-IP egress either way."
  type        = bool
  default     = false
}

# ---------------------------------------------------------------------------
# Container image. Built + pushed by CI (see image module notes). Terraform
# references the tag; it does NOT own the build lifecycle.
# ---------------------------------------------------------------------------
variable "image_tag" {
  description = "ECR image tag to deploy (e.g. a git SHA). Defaults to :latest for the demo."
  type        = string
  default     = "latest"
}

variable "create_ecr" {
  description = "true = TF creates the ECR repo (demo/greenfield). false = look up an EXISTING repo as a data source."
  type        = bool
  default     = true
}

variable "create_codebuild" {
  description = "true = TF creates a demo CodeBuild builder. false = an external pipeline (GitHub Actions) builds & pushes the image."
  type        = bool
  default     = true
}

variable "ecr_repo_name" {
  description = "ECR repo name. Required (must match the existing repo) when create_ecr=false; otherwise defaults to <name_prefix>-gateway."
  type        = string
  default     = ""
}

variable "claude_version" {
  description = "Pinned claude binary version baked into the image (used by the CodeBuild build). 2.1.229+ matters with spend limits on: correct metering of config-mapped upstream model IDs, richer 429 spend messages + client warnings (2.1.225), SSE keepalive pings (2.1.229). Keep developer CLIs on the same version (DISABLE_AUTOUPDATER)."
  type        = string
  default     = "2.1.229"
}

# ---------------------------------------------------------------------------
# RDS
# ---------------------------------------------------------------------------
variable "db_engine_version" {
  type    = string
  default = "16.9"
}

variable "db_instance_class" {
  type    = string
  default = "db.t3.micro"
}

variable "db_allocated_storage" {
  type    = number
  default = 20
}

variable "db_multi_az" {
  description = "Set true for prod HA. With spend limits on, this database is the durable spend/audit/PII store."
  type        = bool
  default     = false
}

# With spend limits enabled (this stack's default — see the admin: block in the
# gateway.yaml template), Postgres holds durable spend counters, caps, audit
# trail, and PII. These default to prod-safe values; the demo tfvars relaxes
# them for clean teardown.
variable "db_deletion_protection" {
  description = "Protect the RDS instance from deletion. Keep true wherever spend limits are real."
  type        = bool
  default     = true
}

variable "db_backup_retention_days" {
  description = "RDS automated backup retention (days)."
  type        = number
  default     = 7
}

variable "db_skip_final_snapshot" {
  description = "true skips the final snapshot on destroy (demo only — unrecoverable spend/audit/PII loss)."
  type        = bool
  default     = false
}

variable "db_username" {
  type    = string
  default = "gwadmin"
}

variable "db_password" {
  description = "RDS master password. Supply via TF_VAR_db_password or a secret store, never commit it."
  type        = string
  sensitive   = true
}

# ---------------------------------------------------------------------------
# ECS sizing
# ---------------------------------------------------------------------------
variable "task_cpu" {
  type    = string
  default = "512"
}

variable "task_memory" {
  type    = string
  default = "1024"
}

variable "desired_count" {
  description = "Number of gateway replicas. Default 2 (AWS-sample parity): stateless replicas across AZs, shared RDS handles the device-grant rendezvous — AZ resilience + zero-downtime deploys. Demo tfvars pins 1 for cost."
  type        = number
  default     = 2
}

# ---------------------------------------------------------------------------
# OIDC / IdP — consumed as an EXTERNAL data source. The IdP itself (Cognito/
# Okta/Entra) is owned outside this module; we only take the issuer + client.
# ---------------------------------------------------------------------------
variable "oidc_issuer" {
  description = "OIDC issuer URL (e.g. Okta/Entra/Cognito issuer)."
  type        = string
}

variable "oidc_client_id" {
  type = string
}

variable "oidc_client_secret" {
  description = "OIDC confidential client secret. Written to Secrets Manager, never rendered into the YAML in plaintext."
  type        = string
  sensitive   = true
}

variable "oidc_groups_claim" {
  description = "Claim carrying group membership. Cognito=cognito:groups, Okta=groups, Entra=roles."
  type        = string
  default     = "groups"
}

variable "oidc_scopes" {
  type    = list(string)
  default = ["openid", "profile", "email"]
}

variable "allowed_email_domains" {
  type    = list(string)
  default = []
}

# ---------------------------------------------------------------------------
# Gateway app config
# ---------------------------------------------------------------------------
variable "public_url" {
  description = "public_url in gateway.yaml. Must resolve to PRIVATE IPs (/login rejects public addresses). Loopback for local dev; internal hostname for a hosted gateway."
  type        = string
  default     = "http://localhost:8090"
}

variable "session_ttl_hours" {
  type    = number
  default = 8
}

variable "admin_groups" {
  description = "IdP groups granted spend-limit admin API access."
  type        = list(string)
  default     = ["ml-leads"]
}

variable "blocked_message" {
  type    = string
  default = "spend cap reached — ping #claude-code-help for an increase"
}

variable "fail_closed_on_error" {
  description = "true = deny requests if the spend backend is unreachable (recommended for PCI). Live default false = fail open."
  type        = bool
  default     = false
}

# ---------------------------------------------------------------------------
# Telemetry (OTLP/HTTP relay target — DataDog in prod)
# ---------------------------------------------------------------------------
variable "otlp_url" {
  description = "OTLP/HTTP destination. Prod: https://api.datadoghq.com/api/v2/otlp"
  type        = string
  default     = "http://localhost:4318"
}

variable "dd_api_key" {
  description = "DataDog API key for the OTLP relay header."
  type        = string
  default     = "dd-demo-key-not-real"
  sensitive   = true
}

# ---------------------------------------------------------------------------
# DNS + TLS — mimics the AWS sample's approach (anthropic-on-aws): the ACM
# cert is BROUGHT, never issued here (CERT_ARN-style input). Import a
# self-signed cert for testing (see import-cert.sh) — the CLI pins its SHA-256
# fingerprint on first /login — or a public DNS-validated cert for prod
# (no prompt). Setting cert_arn enables the HTTPS:443 listener + 80->443
# redirect. Setting zone_name enables the Route 53 record.
# ---------------------------------------------------------------------------
variable "cert_arn" {
  description = "Imported/existing ACM cert ARN for the gateway hostname. Empty = HTTP-only (demo)."
  type        = string
  default     = ""
}

variable "create_private_zone" {
  description = "true = TF creates the Route 53 PRIVATE hosted zone (test). false = use the org's existing zone via zone_id (prod — zones are platform-owned, like the VPC)."
  type        = bool
  default     = false
}

variable "zone_name" {
  description = "Private hosted zone name, e.g. internal.example.com. Empty = no DNS record (demo)."
  type        = string
  default     = ""
}

variable "zone_id" {
  description = "Existing private hosted zone ID (create_private_zone=false)."
  type        = string
  default     = ""
}

variable "gateway_host_label" {
  description = "Host label for the gateway record; FQDN = <label>.<zone_name>."
  type        = string
  default     = "claude-gw"
}
