# RDS Postgres — device grants, rate limits, spend ledger.
# The gateway auto-runs its migrations at boot (needs CREATE TABLE on the app
# role). rds.force_ssl is enforced via the parameter group below, so the
# rendered store config carries ?sslmode=require (boot fails without it).
variable "name_prefix" { type = string }
variable "subnet_ids" { type = list(string) }
variable "sg_id" { type = string }
variable "engine_version" { type = string }
variable "instance_class" { type = string }
variable "allocated_storage" { type = number }
variable "multi_az" { type = bool }
variable "username" { type = string }
variable "password" {
  type      = string
  sensitive = true
}

# Durability knobs. With spend limits enabled (the admin: block in gateway.yaml),
# this database is the durable system of record for spend counters, the caps
# themselves, the admin audit trail, and per-developer PII (principal_emails) —
# lose it and every cap silently vanishes (everyone unlimited until re-set).
# Defaults are prod-safe; the demo tfvars overrides them for clean teardown.
variable "deletion_protection" { type = bool }
variable "backup_retention_days" { type = number }
variable "skip_final_snapshot" { type = bool }

resource "aws_db_subnet_group" "this" {
  name       = "${var.name_prefix}-db"
  subnet_ids = var.subnet_ids
}

resource "aws_db_instance" "this" {
  identifier     = "${var.name_prefix}-pg"
  engine         = "postgres"
  engine_version = var.engine_version
  instance_class = var.instance_class

  allocated_storage = var.allocated_storage
  storage_type      = "gp3"
  storage_encrypted = true

  db_name  = "gateway"
  username = var.username
  password = var.password
  port     = 5432

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [var.sg_id]
  publicly_accessible    = false
  multi_az               = var.multi_az

  # force_ssl so clients must connect with TLS -> URL needs ?sslmode=require
  parameter_group_name = aws_db_parameter_group.this.name

  skip_final_snapshot     = var.skip_final_snapshot
  backup_retention_period = var.backup_retention_days
  deletion_protection     = var.deletion_protection
  apply_immediately       = true
}

resource "aws_db_parameter_group" "this" {
  name   = "${var.name_prefix}-pg16"
  family = "postgres16"

  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }
}

output "address" { value = aws_db_instance.this.address }
output "port" { value = aws_db_instance.this.port }
output "db_name" { value = aws_db_instance.this.db_name }
