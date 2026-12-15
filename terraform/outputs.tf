output "aws_region" { value = var.aws_region }
output "ecs_cluster_name" { value = aws_ecs_cluster.main.name }
output "alb_dns_name" { value = aws_lb.main.dns_name }
output "application_secret_arn" { value = aws_secretsmanager_secret.application.arn }
output "github_actions_role_arn" { value = aws_iam_role.github_actions.arn }
output "service_discovery_namespace" { value = aws_service_discovery_private_dns_namespace.main.name }
output "ecr_repository_urls" { value = { for name, repo in aws_ecr_repository.service : name => repo.repository_url } }
output "ecs_service_names" { value = { for name, svc in aws_ecs_service.service : name => svc.name } }
