# Five Secrets Manager secrets consumed by the task at runtime (ECS secrets:).
# The gateway.yaml references these via $${ENV} and never carries them in plaintext.
# The DB password is stored ALONE (not inside a postgres:// URL): the gateway's
# store.username/password fields accept any characters, while a URL-embedded
# password breaks on @ / # etc. — and non-secret facts (host/port/db) don't
# belong in a secret.
variable "name_prefix" { type = string }
variable "oidc_client_secret" {
  type      = string
  sensitive = true
}
variable "db_password" {
  type      = string
  sensitive = true
}
variable "dd_api_key" {
  type      = string
  sensitive = true
}

# jwt + admin keys are generated here so they never live in tfvars/VCS.
resource "random_password" "jwt" {
  length  = 44
  special = false
}

resource "random_password" "admin" {
  length  = 48
  special = false
}

locals {
  secrets = {
    "oidc-client-secret" = var.oidc_client_secret
    "jwt-secret"         = random_password.jwt.result
    "admin-key"          = random_password.admin.result
    "db-password"        = var.db_password
    "dd-api-key"         = var.dd_api_key
  }
}

resource "aws_secretsmanager_secret" "this" {
  for_each = local.secrets
  name     = "${var.name_prefix}/${each.key}"
  # Demo posture: delete immediately on destroy so the names are reusable by
  # the next apply (a scheduled deletion blocks name reuse for up to 30 days).
  # Every value here is regenerable (jwt/admin) or supplied externally
  # (OIDC/DB/DataDog); for prod, raise this to keep a recovery window.
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "this" {
  for_each      = local.secrets
  secret_id     = aws_secretsmanager_secret.this[each.key].id
  secret_string = each.value
}

# Map logical name -> secret ARN, for the task def `secrets:` block.
# Deliberately read off the VERSION resource (same ARN value): the ECS service
# must not launch until the secret VALUE (AWSCURRENT) exists, or greenfield
# applies race and tasks die with ResourceInitializationError/AWSCURRENT —
# which a first deploy's circuit breaker turns into a FAILED rollout.
output "secret_arns" {
  value = { for k, v in aws_secretsmanager_secret_version.this : k => v.arn }
}
