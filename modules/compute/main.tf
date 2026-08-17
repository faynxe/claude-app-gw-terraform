variable "name_prefix" { type = string }
variable "region" { type = string }
variable "vpc_id" { type = string }
variable "task_subnet_ids" { type = list(string) }
variable "alb_subnet_ids" { type = list(string) }
variable "assign_public_ip" { type = bool }
variable "alb_sg_id" { type = string }
variable "task_sg_id" { type = string }
variable "task_cpu" { type = string }
variable "task_memory" { type = string }
variable "desired_count" { type = number }

variable "repository_url" { type = string }
variable "image_tag" { type = string }
variable "gateway_config" {
  description = "Rendered gateway.yaml contents."
  type        = string
}
variable "secret_arns" {
  description = "Map logical name -> Secrets Manager ARN."
  type        = map(string)
}
variable "otlp_url" { type = string }
variable "cert_arn" {
  description = "ACM cert ARN (brought, never issued — AWS-sample style). Non-empty enables HTTPS:443 + 80->443 redirect."
  type        = string
  default     = ""
}

data "aws_caller_identity" "me" {}

# --- IAM: execution role (pull image, read secrets, write logs) --------------
resource "aws_iam_role" "exec" {
  name = "${var.name_prefix}-exec"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "exec_managed" {
  role       = aws_iam_role.exec.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

resource "aws_iam_role_policy" "exec_secrets" {
  name = "${var.name_prefix}-secrets"
  role = aws_iam_role.exec.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = ["secretsmanager:GetSecretValue"]
      # Every runtime secret PLUS the rendered gateway-config secret created in
      # this module — the task def injects all of them, so the exec role must
      # be able to read every one or the task fails at launch (ResourceInitializationError).
      Resource = concat(values(var.secret_arns), [aws_secretsmanager_secret.config.arn])
    }]
  })
}

# --- IAM: task role (Bedrock invoke + ECS Exec SSM channel) ------------------
resource "aws_iam_role" "task" {
  name = "${var.name_prefix}-task"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "task" {
  name = "${var.name_prefix}-task-pol"
  role = aws_iam_role.task.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "Bedrock"
        Effect = "Allow"
        Action = ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"]
        # Both the cross-region inference profiles AND the foundation models.
        Resource = [
          "arn:aws:bedrock:*::foundation-model/anthropic.*",
          "arn:aws:bedrock:*:${data.aws_caller_identity.me.account_id}:inference-profile/us.anthropic.*"
        ]
      },
      {
        Sid      = "ECSExec"
        Effect   = "Allow"
        Action   = ["ssmmessages:CreateControlChannel", "ssmmessages:CreateDataChannel", "ssmmessages:OpenControlChannel", "ssmmessages:OpenDataChannel"]
        Resource = "*"
      }
    ]
  })
}

# --- Deliver the rendered gateway.yaml as a secret, mounted via env ----------
# The config isn't sensitive per se, but Secrets Manager gives us a clean
# task-def reference and change-detection. Alternative: bake it into the image.
resource "aws_secretsmanager_secret" "config" {
  name = "${var.name_prefix}/gateway-config"
  # Rendered from the template on every apply — nothing to recover. Immediate
  # delete keeps the name reusable across destroy/apply cycles.
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "config" {
  secret_id     = aws_secretsmanager_secret.config.id
  secret_string = var.gateway_config
}

# --- Logs --------------------------------------------------------------------
resource "aws_cloudwatch_log_group" "this" {
  name              = "/ecs/${var.name_prefix}"
  retention_in_days = 14
}

# --- ALB (internal) ----------------------------------------------------------
resource "aws_lb" "this" {
  name               = "${var.name_prefix}-int"
  internal           = true
  load_balancer_type = "application"
  security_groups    = [var.alb_sg_id]
  subnets            = var.alb_subnet_ids
  # IPv4-only + long idle timeout, both per the AWS sample's findings: dual-stack
  # internal ALBs return public-range AAAA records that /login rejects, and
  # streaming responses outlive the 60s default.
  ip_address_type = "ipv4"
  idle_timeout    = 3600
}

resource "aws_lb_target_group" "this" {
  name        = "${var.name_prefix}-tg"
  port        = 8090
  protocol    = "HTTP"
  vpc_id      = var.vpc_id
  target_type = "ip"

  # /healthz (liveness), NOT /readyz — deliberate, per the AWS sample + official
  # docs: /readyz goes not-ready when Postgres is unreachable, so the ALB would
  # drain EVERY replica during a store blip even though signed-in developers'
  # inference still works (bearers verify locally). With /healthz only new
  # sign-ins fail during the outage.
  health_check {
    path                = "/healthz"
    matcher             = "200"
    interval            = 30
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }
}

# :80 — forwards when HTTP-only (no cert), redirects to :443 once a cert is set.
resource "aws_lb_listener" "this" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  dynamic "default_action" {
    for_each = var.cert_arn == "" ? [1] : []
    content {
      type             = "forward"
      target_group_arn = aws_lb_target_group.this.arn
    }
  }

  dynamic "default_action" {
    for_each = var.cert_arn == "" ? [] : [1]
    content {
      type = "redirect"
      redirect {
        port        = "443"
        protocol    = "HTTPS"
        status_code = "HTTP_301"
      }
    }
  }
}

# :443 — only when a cert is brought (cert_arn input, AWS-sample style: the
# cert is a prerequisite this module attaches, never issues).
resource "aws_lb_listener" "https" {
  count             = var.cert_arn == "" ? 0 : 1
  load_balancer_arn = aws_lb.this.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = var.cert_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.this.arn
  }
}

# --- ECS ---------------------------------------------------------------------
resource "aws_ecs_cluster" "this" {
  name = var.name_prefix
}

locals {
  # config delivered as a secret env var, written to disk by the entrypoint.
  runtime_secrets = merge(
    { for k, arn in var.secret_arns : upper(replace(
      lookup({
        "oidc-client-secret" = "OIDC_CLIENT_SECRET"
        "jwt-secret"         = "GATEWAY_JWT_SECRET"
        "admin-key"          = "GATEWAY_ADMIN_WRITE_KEY"
        "db-password"        = "DB_PASSWORD"
        "dd-api-key"         = "DD_API_KEY"
    }, k, k), "-", "_")) => arn },
    # Version's .arn (same value as the secret's) so the task def — and thus
    # the service — waits for the config VALUE to exist. See the secrets
    # module's output note (greenfield AWSCURRENT race).
    { "GATEWAY_CONFIG_YAML" = aws_secretsmanager_secret_version.config.arn }
  )
}

resource "aws_ecs_task_definition" "this" {
  family                   = "${var.name_prefix}-gateway"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.task_cpu
  memory                   = var.task_memory
  execution_role_arn       = aws_iam_role.exec.arn
  task_role_arn            = aws_iam_role.task.arn

  container_definitions = jsonencode([{
    name      = "gateway"
    image     = "${var.repository_url}:${var.image_tag}"
    essential = true

    # Write the rendered config from the injected secret, then launch. Keeps
    # the config out of the image so a policy change is a secret update + new
    # deployment, not an image rebuild.
    entryPoint = ["/bin/sh", "-c"]
    command = [
      "printf '%s' \"$GATEWAY_CONFIG_YAML\" > /etc/claude/gateway.yaml && exec claude gateway --config /etc/claude/gateway.yaml"
    ]

    portMappings = [{ containerPort = 8090, protocol = "tcp" }]

    # DD_API_KEY is deliberately NOT here: plain `environment` values are readable
    # via ecs:DescribeTaskDefinition. All sensitive values ride `secrets:` below.
    environment = [
      { name = "CLAUDE_GATEWAY_ALLOW_LOOPBACK", value = "1" },
      { name = "AWS_REGION", value = var.region },
      { name = "OTLP_URL", value = var.otlp_url },
      { name = "CLAUDE_CONFIG_DIR", value = "/tmp/.claude" },
      { name = "DISABLE_AUTOUPDATER", value = "1" }
    ]

    secrets = [for name, arn in local.runtime_secrets : { name = name, valueFrom = arn }]

    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.this.name
        "awslogs-region"        = var.region
        "awslogs-stream-prefix" = "gw"
      }
    }
  }])
}

resource "aws_ecs_service" "this" {
  name                   = "${var.name_prefix}-gw"
  cluster                = aws_ecs_cluster.this.id
  task_definition        = aws_ecs_task_definition.this.arn
  desired_count          = var.desired_count
  launch_type            = "FARGATE"
  enable_execute_command = true # ECS Exec for in-container verification

  # Boot does real work (Postgres migrations, OIDC discovery, upstream client
  # construction) — don't let the ALB health check kill a task mid-startup.
  health_check_grace_period_seconds = 120

  # A bad deploy fails fast and rolls back instead of crash-looping forever.
  # Relevant here because gateway.yaml arrives via a secret at boot and the
  # gateway is fail-closed on config errors — a bad policy edit IS this case.
  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = var.task_subnet_ids
    security_groups  = [var.task_sg_id]
    assign_public_ip = var.assign_public_ip
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.this.arn
    container_name   = "gateway"
    container_port   = 8090
  }

  depends_on = [aws_lb_listener.this, aws_lb_listener.https]
}

output "alb_dns" { value = aws_lb.this.dns_name }
output "alb_zone_id" { value = aws_lb.this.zone_id }
output "cluster" { value = aws_ecs_cluster.this.name }
output "service" { value = aws_ecs_service.this.name }
