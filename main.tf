# ─────────────────────────────────────────────────────────────
# POC 3 — API Gateway + Cognito JWT + Fargate backend
# ─────────────────────────────────────────────────────────────
# Standalone: creates its own VPC, ALB, ECS service, and API GW.
# Destroys cleanly with `terraform destroy`.
#
# Flow: Client → API Gateway → (JWT check via Cognito) → VPC Link
#                              → internal ALB → ECS Fargate task
# ─────────────────────────────────────────────────────────────

terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.0" }
  }
}

provider "aws" {
  region = var.aws_region
}

# ─── Variables ────────────────────────────────────────────────
variable "env"        { default = "poc3" }
variable "aws_region" { default = "us-east-2" }

# ═════════════════════════════════════════════════════════════
# NETWORK — minimal VPC (2 AZs, public + private subnets, 1 NAT)
# One NAT GW saves $32/mo vs the two-NAT production pattern.
# ═════════════════════════════════════════════════════════════
resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags = { Name = "${var.env}-vpc" }
}

resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "${var.env}-igw" }
}

data "aws_availability_zones" "available" { state = "available" }

resource "aws_subnet" "public" {
  count                   = 2
  vpc_id                  = aws_vpc.main.id
  cidr_block              = cidrsubnet(aws_vpc.main.cidr_block, 8, count.index)
  availability_zone       = data.aws_availability_zones.available.names[count.index]
  map_public_ip_on_launch = true
  tags = { Name = "${var.env}-public-${count.index}" }
}

resource "aws_subnet" "private" {
  count             = 2
  vpc_id            = aws_vpc.main.id
  cidr_block        = cidrsubnet(aws_vpc.main.cidr_block, 8, count.index + 10)
  availability_zone = data.aws_availability_zones.available.names[count.index]
  tags = { Name = "${var.env}-private-${count.index}" }
}

resource "aws_eip" "nat" {
  domain     = "vpc"
  depends_on = [aws_internet_gateway.igw]
}

resource "aws_nat_gateway" "nat" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public[0].id
  tags          = { Name = "${var.env}-nat" }
  depends_on    = [aws_internet_gateway.igw]
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id
  }
}

resource "aws_route_table_association" "public" {
  count          = 2
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.nat.id
  }
}

resource "aws_route_table_association" "private" {
  count          = 2
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}

# ═════════════════════════════════════════════════════════════
# ALB — internal (ONLY reachable via API Gateway VPC Link)
# This is the key security move in POC 3: ALB is no longer public.
# ═════════════════════════════════════════════════════════════
resource "aws_security_group" "alb" {
  name        = "${var.env}-alb"
  description = "Internal ALB only accepts traffic from VPC Link"
  vpc_id      = aws_vpc.main.id

  # Rule added below as separate resource (avoids SG cycle)
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_lb" "main" {
  name               = "${var.env}-alb"
  internal           = true        # ← KEY: not internet-facing
  load_balancer_type = "application"
  subnets            = aws_subnet.private[*].id
  security_groups    = [aws_security_group.alb.id]
}

resource "aws_lb_target_group" "hello" {
  name        = "${var.env}-hello-tg"
  port        = 3000
  protocol    = "HTTP"
  target_type = "ip"
  vpc_id      = aws_vpc.main.id

  health_check {
    path                = "/health"
    interval            = 30
    healthy_threshold   = 2
    unhealthy_threshold = 3
    matcher             = "200"
  }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.main.arn
  port              = 80
  protocol          = "HTTP"
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.hello.arn
  }
}

# ═════════════════════════════════════════════════════════════
# ECS — Fargate service running the hello container
# ═════════════════════════════════════════════════════════════
resource "aws_ecr_repository" "hello" {
  name         = "${var.env}-hello"
  force_delete = true   # allows terraform destroy even with images
}

resource "aws_ecs_cluster" "main" {
  name = "${var.env}-cluster"
}

# Single role for both execution and task — minimal for POC
resource "aws_iam_role" "ecs_task" {
  name = "${var.env}-ecs-task"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ecs_execution" {
  role       = aws_iam_role.ecs_task.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

resource "aws_cloudwatch_log_group" "hello" {
  name              = "/ecs/${var.env}/hello"
  retention_in_days = 1    # POC only — keep costs tiny
}

resource "aws_security_group" "ecs_tasks" {
  name        = "${var.env}-ecs-tasks"
  description = "ECS tasks accept traffic from ALB only"
  vpc_id      = aws_vpc.main.id

  ingress {
    from_port       = 3000
    to_port         = 3000
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_ecs_task_definition" "hello" {
  family                   = "${var.env}-hello"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = "256"
  memory                   = "512"
  execution_role_arn       = aws_iam_role.ecs_task.arn
  task_role_arn            = aws_iam_role.ecs_task.arn

  container_definitions = jsonencode([{
    name      = "hello"
    image     = "${aws_ecr_repository.hello.repository_url}:latest"
    essential = true
    portMappings = [{ containerPort = 3000 }]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.hello.name
        "awslogs-region"        = var.aws_region
        "awslogs-stream-prefix" = "ecs"
      }
    }
    healthCheck = {
      command     = ["CMD-SHELL", "wget -qO- http://localhost:3000/health || exit 1"]
      interval    = 30
      timeout     = 5
      retries     = 3
      startPeriod = 60
    }
  }])
}

resource "aws_ecs_service" "hello" {
  name            = "hello"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.hello.arn
  desired_count   = 1        # POC — one task is enough to learn
  launch_type     = "FARGATE"

  network_configuration {
    subnets          = aws_subnet.private[*].id
    security_groups  = [aws_security_group.ecs_tasks.id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.hello.arn
    container_name   = "hello"
    container_port   = 3000
  }

  depends_on = [aws_lb_listener.http]
}

# ═════════════════════════════════════════════════════════════
# COGNITO — user pool + app client for JWT tokens
# ═════════════════════════════════════════════════════════════
resource "aws_cognito_user_pool" "main" {
  name = "${var.env}-pool"

  username_attributes      = ["email"]
  auto_verified_attributes = ["email"]

  password_policy {
    minimum_length    = 8
    require_uppercase = false
    require_numbers   = false
    require_symbols   = false
  }
}

resource "aws_cognito_user_pool_client" "app" {
  name            = "app-client"
  user_pool_id    = aws_cognito_user_pool.main.id
  generate_secret = false

  explicit_auth_flows = [
    "ALLOW_USER_PASSWORD_AUTH",
    "ALLOW_REFRESH_TOKEN_AUTH"
  ]

  access_token_validity  = 1
  refresh_token_validity = 30
  id_token_validity      = 1
  token_validity_units {
    access_token  = "hours"
    refresh_token = "days"
    id_token      = "hours"
  }
}

# ═════════════════════════════════════════════════════════════
# API GATEWAY — HTTP API with JWT authorizer + VPC Link to ALB
# ═════════════════════════════════════════════════════════════
resource "aws_apigatewayv2_api" "main" {
  name          = "${var.env}-api"
  protocol_type = "HTTP"
}

resource "aws_apigatewayv2_stage" "main" {
  api_id      = aws_apigatewayv2_api.main.id
  name        = "$default"
  auto_deploy = true

  default_route_settings {
    throttling_rate_limit  = 1000
    throttling_burst_limit = 2000
  }
}

resource "aws_apigatewayv2_authorizer" "cognito" {
  api_id           = aws_apigatewayv2_api.main.id
  authorizer_type  = "JWT"
  identity_sources = ["$request.header.Authorization"]
  name             = "cognito-jwt"

  jwt_configuration {
    issuer   = "https://cognito-idp.${var.aws_region}.amazonaws.com/${aws_cognito_user_pool.main.id}"
    audience = [aws_cognito_user_pool_client.app.id]
  }
}

# VPC Link private tunnel from API GW to internal ALB
resource "aws_security_group" "vpc_link" {
  name   = "${var.env}-vpc-link"
  vpc_id = aws_vpc.main.id
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# Allow VPC Link traffic to reach the internal ALB
resource "aws_security_group_rule" "alb_from_vpc_link" {
  type                     = "ingress"
  from_port                = 80
  to_port                  = 80
  protocol                 = "tcp"
  security_group_id        = aws_security_group.alb.id
  source_security_group_id = aws_security_group.vpc_link.id
  description              = "API GW VPC Link to internal ALB"
}

resource "aws_apigatewayv2_vpc_link" "main" {
  name               = "${var.env}-vpc-link"
  security_group_ids = [aws_security_group.vpc_link.id]
  subnet_ids         = aws_subnet.private[*].id
}

resource "aws_apigatewayv2_integration" "alb" {
  api_id                 = aws_apigatewayv2_api.main.id
  integration_type       = "HTTP_PROXY"
  integration_uri        = aws_lb_listener.http.arn
  integration_method     = "ANY"
  connection_type        = "VPC_LINK"
  connection_id          = aws_apigatewayv2_vpc_link.main.id
  payload_format_version = "1.0"
}

# Public route — no auth, useful for health checks
resource "aws_apigatewayv2_route" "health" {
  api_id    = aws_apigatewayv2_api.main.id
  route_key = "GET /health"
  target    = "integrations/${aws_apigatewayv2_integration.alb.id}"
}

# Protected routes — JWT required
resource "aws_apigatewayv2_route" "hello" {
  api_id             = aws_apigatewayv2_api.main.id
  route_key          = "ANY /hello/{proxy+}"
  target             = "integrations/${aws_apigatewayv2_integration.alb.id}"
  authorization_type = "JWT"
  authorizer_id      = aws_apigatewayv2_authorizer.cognito.id
}

resource "aws_apigatewayv2_route" "hello_root" {
  api_id             = aws_apigatewayv2_api.main.id
  route_key          = "ANY /hello"
  target             = "integrations/${aws_apigatewayv2_integration.alb.id}"
  authorization_type = "JWT"
  authorizer_id      = aws_apigatewayv2_authorizer.cognito.id
}

# ═════════════════════════════════════════════════════════════
# OUTPUTS
# ═════════════════════════════════════════════════════════════
output "api_url" {
  description = "Public API Gateway URL use this for all requests"
  value       = aws_apigatewayv2_stage.main.invoke_url
}

output "ecr_url" {
  description = "ECR repo push hello image here before first deploy"
  value       = aws_ecr_repository.hello.repository_url
}

output "cluster_name" {
  value = aws_ecs_cluster.main.name
}

output "cognito_client_id" {
  description = "Use this when signing up / logging in"
  value       = aws_cognito_user_pool_client.app.id
}

output "cognito_pool_id" {
  value = aws_cognito_user_pool.main.id
}

output "alb_dns_internal" {
  description = "Internal ALB  NOT reachable from internet (just for reference)"
  value       = aws_lb.main.dns_name
}
