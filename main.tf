# Root module: wires network -> data -> secrets -> image -> compute.
# The gateway.yaml is rendered here (templatefile) and handed to compute.
#
# NOT owned by Terraform (by design — see README.md):
#   - the container image build (CI pushes :<sha>, we consume image_tag)
#   - the IdP (consumed as issuer/client vars; owned by your identity team)
#   - spend caps (runtime gateway API calls; see spend_caps.sh, run post-apply)

module "vpc" {
  count       = var.create_vpc ? 1 : 0
  source      = "./modules/vpc"
  name_prefix = var.name_prefix
  cidr        = var.vpc_cidr
}

locals {
  # Networking resolves from the created module OR the existing-VPC inputs.
  vpc_id          = var.create_vpc ? module.vpc[0].vpc_id : var.vpc_id
  task_subnet_ids = var.create_vpc ? module.vpc[0].subnet_ids : var.task_subnet_ids
  alb_subnet_ids  = var.create_vpc ? module.vpc[0].subnet_ids : var.alb_subnet_ids

  # DNS + TLS (AWS-sample style): with a zone and a brought cert, the gateway's
  # public_url becomes the private https hostname; otherwise the var (loopback demo).
  gateway_fqdn = var.zone_name != "" ? "${var.gateway_host_label}.${var.zone_name}" : ""
  public_url   = local.gateway_fqdn != "" && var.cert_arn != "" ? "https://${local.gateway_fqdn}" : var.public_url

  gateway_config = templatefile("${path.module}/templates/gateway.yaml.tftpl", {
    public_url            = local.public_url
    oidc_issuer           = var.oidc_issuer
    oidc_client_id        = var.oidc_client_id
    oidc_groups_claim     = var.oidc_groups_claim
    scopes                = join(", ", var.oidc_scopes)
    allowed_email_domains = join(", ", var.allowed_email_domains)
    session_ttl_hours     = var.session_ttl_hours
    region                = var.region
    admin_groups          = join(", ", var.admin_groups)
    blocked_message       = var.blocked_message
    fail_closed_on_error  = var.fail_closed_on_error
    # store: — non-secret DB facts rendered inline (sslmode=require per RDS
    # force_ssl); the password alone rides Secrets Manager -> $DB_PASSWORD.
    db_host     = module.data.address
    db_port     = module.data.port
    db_name     = module.data.db_name
    db_username = var.db_username
  })
}

module "network" {
  source        = "./modules/network"
  name_prefix   = var.name_prefix
  vpc_id        = local.vpc_id
  ingress_cidrs = var.ingress_cidrs
}

# Optional (AWS-sample parity): private connectivity for the gateway's AWS
# traffic. Works with the created VPC AND a reused one — but see the variable's
# one-endpoint-per-service-per-VPC + cost caveats before enabling.
module "endpoints" {
  count               = var.create_vpc_endpoints ? 1 : 0
  source              = "./modules/endpoints"
  name_prefix         = var.name_prefix
  region              = var.region
  vpc_id              = local.vpc_id
  subnet_ids          = local.task_subnet_ids
  task_sg_id          = module.network.task_sg_id
  extra_client_sg_ids = var.endpoint_client_sg_ids
}

module "data" {
  source                = "./modules/data"
  name_prefix           = var.name_prefix
  subnet_ids            = local.alb_subnet_ids
  sg_id                 = module.network.rds_sg_id
  engine_version        = var.db_engine_version
  instance_class        = var.db_instance_class
  allocated_storage     = var.db_allocated_storage
  multi_az              = var.db_multi_az
  username              = var.db_username
  password              = var.db_password
  deletion_protection   = var.db_deletion_protection
  backup_retention_days = var.db_backup_retention_days
  skip_final_snapshot   = var.db_skip_final_snapshot
}

module "secrets" {
  source             = "./modules/secrets"
  name_prefix        = var.name_prefix
  oidc_client_secret = var.oidc_client_secret
  db_password        = var.db_password
  dd_api_key         = var.dd_api_key
}

module "image" {
  source           = "./modules/image"
  name_prefix      = var.name_prefix
  region           = var.region
  claude_version   = var.claude_version
  create_ecr       = var.create_ecr
  create_codebuild = var.create_codebuild
  ecr_repo_name    = var.ecr_repo_name
}

module "compute" {
  source           = "./modules/compute"
  name_prefix      = var.name_prefix
  region           = var.region
  vpc_id           = local.vpc_id
  task_subnet_ids  = local.task_subnet_ids
  alb_subnet_ids   = local.alb_subnet_ids
  assign_public_ip = var.assign_public_ip
  alb_sg_id        = module.network.alb_sg_id
  task_sg_id       = module.network.task_sg_id
  task_cpu         = var.task_cpu
  task_memory      = var.task_memory
  desired_count    = var.desired_count
  repository_url   = module.image.repository_url
  image_tag        = var.image_tag
  gateway_config   = local.gateway_config
  secret_arns      = module.secrets.secret_arns
  otlp_url         = var.otlp_url
  cert_arn         = var.cert_arn
}

# Private-zone record -> internal ALB. Zone is org-owned in prod (zone_id);
# created here only for self-contained testing (create_private_zone=true).
module "dns" {
  count        = var.zone_name != "" ? 1 : 0
  source       = "./modules/dns"
  name_prefix  = var.name_prefix
  create_zone  = var.create_private_zone
  zone_name    = var.zone_name
  zone_id      = var.zone_id
  vpc_id       = local.vpc_id
  record_fqdn  = local.gateway_fqdn
  alb_dns_name = module.compute.alb_dns
  alb_zone_id  = module.compute.alb_zone_id
}
