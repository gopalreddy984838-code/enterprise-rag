data "aws_availability_zones" "available" { state = "available" }
locals {
  name = "${var.project_name}-${var.environment}"
  azs = slice(data.aws_availability_zones.available.names, 0, 2)
  services = {
    api = { port = 8080, cpu = 512, memory = 1024, path = "/health" }
    ui = { port = 8501, cpu = 512, memory = 1024, path = "/_stcore/health" }
    evals = { port = 8502, cpu = 512, memory = 1024, path = "/_stcore/health" }
    litellm = { port = 4000, cpu = 512, memory = 1024, path = "/health/liveliness" }
  }
  secret_keys = ["NEON_DB_URL", "JINA_API_KEY", "QDRANT_URL", "QDRANT_API_KEY", "UPSTASH_REDIS_REST_URL", "UPSTASH_REDIS_REST_TOKEN", "LITELLM_MASTER_KEY", "RAG_API_KEY", "AICREDITS_API_KEY", "AICREDITS_BASE_URL", "LOGFIRE_TOKEN", "LANGSMITH_API_KEY"]
}

# Reuse the original public VPC networking foundation.
resource "aws_vpc" "main" {
  cidr_block = var.vpc_cidr
  enable_dns_support = true
  enable_dns_hostnames = true
  tags = { Name = local.name }
}
resource "aws_internet_gateway" "main" { vpc_id = aws_vpc.main.id
  tags = { Name = "${local.name}-igw" } }
resource "aws_subnet" "public" {
  count = 2
  vpc_id = aws_vpc.main.id
  availability_zone = local.azs[count.index]
  cidr_block = cidrsubnet(var.vpc_cidr, 8, count.index)
  map_public_ip_on_launch = true
  tags = { Name = "${local.name}-public-${count.index + 1}" }
}
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route { cidr_block = "0.0.0.0/0"
  gateway_id = aws_internet_gateway.main.id }
  tags = { Name = "${local.name}-public" }
}
resource "aws_route_table_association" "public" {
  count = 2
  subnet_id = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}
resource "aws_security_group" "alb" {
  name = "${local.name}-alb"
  description = "Public HTTP ingress to ALB"
  vpc_id = aws_vpc.main.id
  ingress { from_port = 80
  to_port = 80
  protocol = "tcp"
  cidr_blocks = ["0.0.0.0/0"] }
  egress { from_port = 0
  to_port = 0
  protocol = "-1"
  cidr_blocks = ["0.0.0.0/0"] }
  tags = { Name = "${local.name}-alb" }
}
resource "aws_security_group" "ecs" {
  name = "${local.name}-ecs"
  description = "ALB ingress and internal ECS traffic"
  vpc_id = aws_vpc.main.id
  dynamic "ingress" {
    for_each = [8080, 8501, 8502]
    content { from_port = ingress.value
  to_port = ingress.value
  protocol = "tcp"
  security_groups = [aws_security_group.alb.id] }
  }
  ingress { description = "ECS internal service communication"
  from_port = 0
  to_port = 65535
  protocol = "tcp"
  self = true }
  egress { from_port = 0
  to_port = 0
  protocol = "-1"
  cidr_blocks = ["0.0.0.0/0"] }
  tags = { Name = "${local.name}-ecs" }
}

resource "aws_ecr_repository" "service" {
  for_each = local.services
  name = "${local.name}-${each.key}"
  image_tag_mutability = "IMMUTABLE"
  image_scanning_configuration { scan_on_push = true }
  tags = { Name = "${local.name}-${each.key}" }
}
# Secret container only. Populate values out-of-band so credentials are not stored in Terraform state.
resource "aws_secretsmanager_secret" "application" {
  name = "${local.name}/application"
  recovery_window_in_days = 7
  tags = { Name = "${local.name}-application-secrets" }
}
data "aws_iam_policy_document" "ecs_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]
    principals { type = "Service"
  identifiers = ["ecs-tasks.amazonaws.com"] }
  }
}
resource "aws_iam_role" "execution" { name = "${local.name}-ecs-execution"
  assume_role_policy = data.aws_iam_policy_document.ecs_assume_role.json }
resource "aws_iam_role_policy_attachment" "execution_managed" {
  role = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}
resource "aws_iam_role_policy" "execution_secrets" {
  name = "${local.name}-read-secrets"
  role = aws_iam_role.execution.id
  policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Action = ["secretsmanager:GetSecretValue"], Resource = aws_secretsmanager_secret.application.arn }] })
}
resource "aws_iam_role" "task" { name = "${local.name}-ecs-task"
  assume_role_policy = data.aws_iam_policy_document.ecs_assume_role.json }
resource "aws_ecs_cluster" "main" { name = "${local.name}-cluster"
  tags = { Name = "${local.name}-cluster" } }
resource "aws_service_discovery_private_dns_namespace" "main" {
  name = var.service_discovery_namespace
  description = "Private service discovery for Enterprise Agentic RAG"
  vpc = aws_vpc.main.id
}
resource "aws_service_discovery_service" "service" {
  for_each = local.services
  name = each.key
  dns_config {
    namespace_id = aws_service_discovery_private_dns_namespace.main.id
    dns_records { ttl = 10
  type = "A" }
    routing_policy = "MULTIVALUE"
  }
  health_check_custom_config { failure_threshold = 1 }
}
resource "aws_cloudwatch_log_group" "service" {
  for_each = local.services
  name = "/ecs/${local.name}/${each.key}"
  retention_in_days = var.log_retention_days
}
resource "aws_ecs_task_definition" "service" {
  for_each = local.services
  family = "${local.name}-${each.key}"
  requires_compatibilities = ["FARGATE"]
  network_mode = "awsvpc"
  cpu = tostring(each.value.cpu)
  memory = tostring(each.value.memory)
  execution_role_arn = aws_iam_role.execution.arn
  task_role_arn = aws_iam_role.task.arn
  container_definitions = jsonencode([{
    name = each.key
    image = "public.ecr.aws/docker/library/busybox:latest"
    essential = true
    command = ["sh", "-c", "echo Waiting for CI deployment
  sleep 3600"]
    portMappings = [{ containerPort = each.value.port, protocol = "tcp" }]
    environment = [
      { name = "BACKEND_URL", value = "http://api.${var.service_discovery_namespace}:8080" },
      { name = "LITELLM_PROXY_URL", value = "http://litellm.${var.service_discovery_namespace}:4000/v1" },
      { name = "LITELLM_CHAT_ALIAS", value = "chat" },
      { name = "LITELLM_EVAL_ALIAS", value = "evaluation" },
      { name = "STRICT_STARTUP", value = "false" },
      { name = "STREAMLIT_SERVER_BASE_URL_PATH", value = each.key == "evals" ? "evals" : "" }
    ]
    secrets = [for key in local.secret_keys : { name = key, valueFrom = "${aws_secretsmanager_secret.application.arn}:${key}::" }]
    logConfiguration = { logDriver = "awslogs", options = { awslogs-group = aws_cloudwatch_log_group.service[each.key].name, awslogs-region = var.aws_region, awslogs-stream-prefix = "ecs" } }
  }])
  depends_on = [aws_iam_role_policy.execution_secrets]
}
resource "aws_lb" "main" {
  name = substr("${local.name}-alb", 0, 32)
  load_balancer_type = "application"
  internal = false
  security_groups = [aws_security_group.alb.id]
  subnets = aws_subnet.public[*].id
  tags = { Name = "${local.name}-alb" }
}
resource "aws_lb_target_group" "public_service" {
  for_each = { for key, val in local.services : key => val if contains(["api", "ui", "evals"], key) }
  name = substr("${local.name}-${each.key}", 0, 32)
  port = each.value.port
  protocol = "HTTP"
  target_type = "ip"
  vpc_id = aws_vpc.main.id
  health_check { path = each.value.path
  matcher = "200-399"
  healthy_threshold = 2
  unhealthy_threshold = 3
  interval = 30
  timeout = 5 }
  tags = { Name = "${local.name}-${each.key}" }
}
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.main.arn
  port = 80
  protocol = "HTTP"
  default_action { type = "forward"
  target_group_arn = aws_lb_target_group.public_service["ui"].arn }
}
resource "aws_lb_listener_rule" "api" {
  listener_arn = aws_lb_listener.http.arn
  priority = 10
  action { type = "forward"
  target_group_arn = aws_lb_target_group.public_service["api"].arn }
  condition { path_pattern { values = ["/query", "/query/*", "/health", "/ready", "/metrics", "/graph"] } }
}
resource "aws_lb_listener_rule" "evals" {
  listener_arn = aws_lb_listener.http.arn
  priority = 20
  action { type = "forward"
  target_group_arn = aws_lb_target_group.public_service["evals"].arn }
  condition { path_pattern { values = ["/evals/*"] } }
}
resource "aws_ecs_service" "service" {
  for_each = local.services
  name = "${local.name}-${each.key}"
  cluster = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.service[each.key].arn
  desired_count = each.key == "evals" ? 0 : 1
  launch_type = "FARGATE"
  network_configuration { subnets = aws_subnet.public[*].id
  security_groups = [aws_security_group.ecs.id]
  assign_public_ip = true }
  dynamic "load_balancer" {
    for_each = contains(["api", "ui", "evals"], each.key) ? [1] : []
    content { target_group_arn = aws_lb_target_group.public_service[each.key].arn
  container_name = each.key
  container_port = each.value.port }
  }
  service_registries { registry_arn = aws_service_discovery_service.service[each.key].arn }
  depends_on = [aws_lb_listener.http, aws_iam_role_policy_attachment.execution_managed, aws_iam_role_policy.execution_secrets]
  lifecycle { ignore_changes = [desired_count, task_definition] }
  tags = { Name = "${local.name}-${each.key}" }
}

# GitHub Actions OIDC role, following the supplied deployment role pattern.
data "aws_iam_policy_document" "github_assume_role" {
  statement {
    effect = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals { type = "Federated"
  identifiers = [var.github_oidc_provider_arn] }
    condition { test = "StringEquals"
  variable = "token.actions.githubusercontent.com:aud"
  values = ["sts.amazonaws.com"] }
    condition { test = "StringEquals"
  variable = "token.actions.githubusercontent.com:sub"
  values = ["repo:${var.github_owner}/${var.github_repository}:ref:refs/heads/${var.github_branch}"] }
  }
}
resource "aws_iam_role" "github_actions" { name = "${local.name}-github-actions"
  assume_role_policy = data.aws_iam_policy_document.github_assume_role.json
  tags = { Name = "${local.name}-github-actions" } }
resource "aws_iam_role_policy" "github_deploy" {
  name = "${local.name}-github-deploy"
  role = aws_iam_role.github_actions.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["ecr:GetAuthorizationToken"], Resource = "*" },
      { Effect = "Allow", Action = ["ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage", "ecr:CompleteLayerUpload", "ecr:GetDownloadUrlForLayer", "ecr:InitiateLayerUpload", "ecr:PutImage", "ecr:UploadLayerPart"], Resource = [for repo in aws_ecr_repository.service : repo.arn] },
      { Effect = "Allow", Action = ["ecs:DescribeTaskDefinition", "ecs:RegisterTaskDefinition", "ecs:DescribeServices"], Resource = "*" },
      { Effect = "Allow", Action = ["ecs:UpdateService"], Resource = [for svc in aws_ecs_service.service : svc.id] },
      { Effect = "Allow", Action = ["iam:PassRole"], Resource = [aws_iam_role.execution.arn, aws_iam_role.task.arn], Condition = { StringEquals = { "iam:PassedToService" = "ecs-tasks.amazonaws.com" } } }
    ]
  })
}
