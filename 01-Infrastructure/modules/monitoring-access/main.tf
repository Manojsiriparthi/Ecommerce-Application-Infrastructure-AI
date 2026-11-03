terraform {
  required_providers {
    aws = {
      source = "hashicorp/aws"
    }
    tls = {
      source = "hashicorp/tls"
    }
  }
}

# =============================================================================
# Team-only admin ALB for Argo CD, Grafana, Prometheus, Kibana.
# Internet-facing DNS, but every path requires a Cognito login (MFA enforced).
# Managed in Terraform because the Gateway API controller has no Cognito action.
# =============================================================================

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  name = "${var.project_name}-admin"

  # Path prefix -> backend port. Must match the Services exposed by the cluster.
  admin_services = {
    argocd = {
      path = "/argocd"
      port = 80
    }
    grafana = {
      path = "/grafana"
      port = 80
    }
    prometheus = {
      path = "/prometheus"
      port = 9090
    }
    kibana = {
      path = "/kibana"
      port = 5601
    }
  }

  # Tools that cannot run under a sub-path (no base-path support, and the ALB
  # cannot strip prefixes), so each gets its own HTTPS port on this ALB and is
  # served from root. Cognito login is still required on every port.
  admin_tools = {
    kubecost = {
      listener_port = 8443
      port          = 9090
    }
    goldilocks = {
      listener_port = 8444
      port          = 80
    }
    kubeshark = {
      listener_port = 8445
      port          = 8899
    }
  }
}

# -----------------------------------------------------------------------------
# Self-signed certificate (no domain). Browsers show one warning.
# -----------------------------------------------------------------------------
resource "tls_private_key" "admin" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "admin" {
  private_key_pem = tls_private_key.admin.private_key_pem

  subject {
    common_name  = local.name
    organization = var.project_name
  }

  validity_period_hours = 8760
  allowed_uses          = ["key_encipherment", "digital_signature", "server_auth"]
}

resource "aws_acm_certificate" "admin" {
  private_key      = tls_private_key.admin.private_key_pem
  certificate_body = tls_self_signed_cert.admin.cert_pem

  tags = {
    Name    = "${local.name}-selfsigned"
    Project = var.project_name
  }
}

# -----------------------------------------------------------------------------
# Security group: 443 for users, 80 only to redirect to 443.
# -----------------------------------------------------------------------------
resource "aws_security_group" "alb" {
  name        = "${local.name}-alb-sg"
  description = "Admin ALB - HTTPS/HTTP in, all egress"
  vpc_id      = var.vpc_id

  ingress {
    description = "HTTPS"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "HTTP (redirects to HTTPS)"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "Team tool ports (Cognito login required)"
    from_port   = 8443
    to_port     = 8445
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name    = "${local.name}-alb-sg"
    Project = var.project_name
  }
}

# -----------------------------------------------------------------------------
# Application Load Balancer
# -----------------------------------------------------------------------------
resource "aws_lb" "admin" {
  name               = substr("${local.name}-alb", 0, 32)
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = var.public_subnet_ids

  tags = {
    Name    = "${local.name}-alb"
    Project = var.project_name
  }
}

# -----------------------------------------------------------------------------
# Cognito: team user pool (admin-created users, MFA required)
# -----------------------------------------------------------------------------
resource "aws_cognito_user_pool" "team" {
  name = "${local.name}-team"

  username_attributes      = ["email"]
  auto_verified_attributes = ["email"]

  mfa_configuration = "ON"
  software_token_mfa_configuration {
    enabled = true
  }

  admin_create_user_config {
    allow_admin_create_user_only = true
  }

  password_policy {
    minimum_length                   = 12
    require_lowercase                = true
    require_uppercase                = true
    require_numbers                  = true
    require_symbols                  = true
    temporary_password_validity_days = 7
  }

  account_recovery_setting {
    recovery_mechanism {
      name     = "verified_email"
      priority = 1
    }
  }

  tags = {
    Project = var.project_name
  }
}

# Domain prefix must be globally unique, so it includes the account ID.
resource "aws_cognito_user_pool_domain" "team" {
  domain       = "${var.project_name}-${data.aws_caller_identity.current.account_id}"
  user_pool_id = aws_cognito_user_pool.team.id
}

resource "aws_cognito_user_pool_client" "alb" {
  name         = "${local.name}-alb-client"
  user_pool_id = aws_cognito_user_pool.team.id

  generate_secret                      = true
  allowed_oauth_flows_user_pool_client = true
  allowed_oauth_flows                  = ["code"]
  allowed_oauth_scopes                 = ["openid", "email", "profile"]
  supported_identity_providers         = ["COGNITO"]

  # ALB handles the OAuth callback at /oauth2/idpresponse.
  callback_urls = concat(
    ["https://${aws_lb.admin.dns_name}/oauth2/idpresponse"],
    [for t in local.admin_tools : "https://${aws_lb.admin.dns_name}:${t.listener_port}/oauth2/idpresponse"]
  )
  logout_urls = ["https://${aws_lb.admin.dns_name}/"]

  prevent_user_existence_errors = "ENABLED"
}

resource "aws_cognito_user" "team" {
  for_each = toset(var.team_emails)

  user_pool_id = aws_cognito_user_pool.team.id
  username     = each.value

  attributes = {
    email          = each.value
    email_verified = "true"
  }

  # Cognito emails a temporary password, so no password enters Terraform state.
  desired_delivery_mediums = ["EMAIL"]
  force_alias_creation     = false
}

# -----------------------------------------------------------------------------
# Target groups: pods are registered by TargetGroupBinding (IP mode).
# -----------------------------------------------------------------------------
resource "aws_lb_target_group" "admin" {
  for_each = local.admin_services

  name        = substr("${local.name}-${each.key}", 0, 32)
  port        = each.value.port
  protocol    = "HTTP"
  target_type = "ip"
  vpc_id      = var.vpc_id

  health_check {
    path    = each.key == "kibana" ? "/kibana/api/status" : "/"
    matcher = "200-399"
  }

  tags = {
    Name    = "${local.name}-${each.key}"
    Project = var.project_name
  }
}

# -----------------------------------------------------------------------------
# Listeners
# -----------------------------------------------------------------------------
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.admin.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "redirect"
    redirect {
      port        = "443"
      protocol    = "HTTPS"
      status_code = "HTTP_301"
    }
  }
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.admin.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = aws_acm_certificate.admin.arn

  default_action {
    type = "fixed-response"
    fixed_response {
      content_type = "text/plain"
      message_body = "Not found"
      status_code  = "404"
    }
  }
}

# Team tools on their own port: 1) Cognito login, 2) forward to the service.
resource "aws_lb_target_group" "tool" {
  for_each = local.admin_tools

  name        = substr("${local.name}-${each.key}", 0, 32)
  port        = each.value.port
  protocol    = "HTTP"
  target_type = "ip"
  vpc_id      = var.vpc_id

  health_check {
    path    = "/"
    matcher = "200-399"
  }

  tags = {
    Name    = "${local.name}-${each.key}"
    Project = var.project_name
  }
}

resource "aws_lb_listener" "tool" {
  for_each = local.admin_tools

  load_balancer_arn = aws_lb.admin.arn
  port              = each.value.listener_port
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = aws_acm_certificate.admin.arn

  default_action {
    type  = "authenticate-cognito"
    order = 1

    authenticate_cognito {
      user_pool_arn       = aws_cognito_user_pool.team.arn
      user_pool_client_id = aws_cognito_user_pool_client.alb.id
      user_pool_domain    = aws_cognito_user_pool_domain.team.domain
      session_timeout     = 3600
    }
  }

  default_action {
    type             = "forward"
    order            = 2
    target_group_arn = aws_lb_target_group.tool[each.key].arn
  }
}

# Each admin path: 1) Cognito login, 2) forward to the service.
resource "aws_lb_listener_rule" "admin" {
  for_each = local.admin_services

  listener_arn = aws_lb_listener.https.arn
  priority     = 100 + index(keys(local.admin_services), each.key)

  action {
    type  = "authenticate-cognito"
    order = 1

    authenticate_cognito {
      user_pool_arn              = aws_cognito_user_pool.team.arn
      user_pool_client_id        = aws_cognito_user_pool_client.alb.id
      user_pool_domain           = aws_cognito_user_pool_domain.team.domain
      session_timeout            = 3600
      on_unauthenticated_request = "authenticate"
    }
  }

  action {
    type             = "forward"
    order            = 2
    target_group_arn = aws_lb_target_group.admin[each.key].arn
  }

  condition {
    path_pattern {
      values = [each.value.path, "${each.value.path}/*"]
    }
  }
}

# Publish each target group ARN to SSM so the deploy script can render TargetGroupBindings.
resource "aws_ssm_parameter" "admin_tg_arn" {
  for_each = merge(
    { for k, tg in aws_lb_target_group.admin : k => tg.arn },
    { for k, tg in aws_lb_target_group.tool : k => tg.arn }
  )

  name  = "/${var.project_name}/${var.environment}/admin/tg-arn/${each.key}"
  type  = "String"
  value = each.value
}
