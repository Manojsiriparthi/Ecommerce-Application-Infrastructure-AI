output "admin_alb_dns_name" {
  description = "DNS name of the team-only admin ALB (open https://<dns>/argocd, /grafana, /prometheus, /kibana)"
  value       = aws_lb.admin.dns_name
}

output "target_group_arns" {
  description = "Target group ARN per admin service. Use these in TargetGroupBinding manifests."
  value = merge(
    { for k, tg in aws_lb_target_group.admin : k => tg.arn },
    { for k, tg in aws_lb_target_group.tool : k => tg.arn }
  )
}

output "tool_urls" {
  description = "Cognito-protected URLs for tools that run on their own port"
  value       = { for k, t in local.admin_tools : k => "https://${aws_lb.admin.dns_name}:${t.listener_port}/" }
}

output "cognito_user_pool_id" {
  description = "Cognito user pool that holds team logins"
  value       = aws_cognito_user_pool.team.id
}

output "cognito_hosted_domain" {
  description = "Cognito hosted login domain"
  value       = "${aws_cognito_user_pool_domain.team.domain}.auth.${data.aws_region.current.region}.amazoncognito.com"
}
