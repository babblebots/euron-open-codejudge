locals {
  name     = "euron-prod"
  hostname = "code.babblebots.ai"
  api_port = 8080
  vpc_cidr = "10.41.0.0/16"
  # Two zones: the load balancer and the database subnet group each need two.
  az_index = { "ap-south-1a" = 0, "ap-south-1b" = 1 }
  images   = ["euron-api", "euron-judge", "euron-web"]
  # Generated here, read by the machine at boot. Names only appear in docs.
  secrets = ["SESSION_SECRET", "INVITE_TOKEN_PEPPER", "JUDGE_TOKEN", "LOCAL_MASTER_KEY",
  "POSTGRES_PASSWORD", "CODEJUDGE_ADMIN_PASSWORD"]
}

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}
data "aws_ssm_parameter" "al2023_arm64" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64"
}

# The certificate already in this account. Terraform never creates or changes it.
data "aws_acm_certificate" "wildcard" {
  domain      = "*.babblebots.ai"
  statuses    = ["ISSUED"]
  most_recent = true
}

# ── network: its own VPC, no peering, no route to anything Babblebots ─────────
resource "aws_vpc" "this" {
  cidr_block           = local.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = local.name }
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id
  tags   = { Name = local.name }
}

# Public: the load balancer (both zones) and the machine (var.machine_az).
resource "aws_subnet" "public" {
  for_each          = local.az_index
  vpc_id            = aws_vpc.this.id
  cidr_block        = cidrsubnet(local.vpc_cidr, 8, each.value)
  availability_zone = each.key
  tags              = { Name = "${local.name}-public-${each.key}" }
}

# Private: the database only. The route table has the VPC's local route and nothing else.
resource "aws_subnet" "private" {
  for_each          = local.az_index
  vpc_id            = aws_vpc.this.id
  cidr_block        = cidrsubnet(local.vpc_cidr, 8, 10 + each.value)
  availability_zone = each.key
  tags              = { Name = "${local.name}-private-${each.key}" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.this.id
  }
  tags = { Name = "${local.name}-public" }
}

resource "aws_route_table_association" "public" {
  for_each       = aws_subnet.public
  subnet_id      = each.value.id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.this.id
  tags   = { Name = "${local.name}-private" }
}

resource "aws_route_table_association" "private" {
  for_each       = aws_subnet.private
  subnet_id      = each.value.id
  route_table_id = aws_route_table.private.id
}

# ── security groups: internet -> load balancer -> machine -> database ────────
resource "aws_security_group" "alb" {
  name        = "${local.name}-alb"
  description = "Euron prod load balancer: HTTPS and HTTP from the internet"
  vpc_id      = aws_vpc.this.id
  tags        = { Name = "${local.name}-alb" }
}

resource "aws_vpc_security_group_ingress_rule" "alb_https" {
  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

# 80 only to redirect to HTTPS.
resource "aws_vpc_security_group_ingress_rule" "alb_http" {
  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

resource "aws_vpc_security_group_egress_rule" "alb_to_machine" {
  security_group_id            = aws_security_group.alb.id
  referenced_security_group_id = aws_security_group.machine.id
  ip_protocol                  = "tcp"
  from_port                    = local.api_port
  to_port                      = local.api_port
}

# No SSH: admin access is SSM Session Manager. The API port is open to the load
# balancer only; the machine's outbound traffic is open (no NAT: it pulls images,
# talks to SSM and S3 through its own public address).
resource "aws_security_group" "machine" {
  name        = local.name
  description = "Euron prod machine: the API port from the load balancer only"
  vpc_id      = aws_vpc.this.id
  tags        = { Name = local.name }
}

resource "aws_vpc_security_group_ingress_rule" "machine_api" {
  security_group_id            = aws_security_group.machine.id
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = local.api_port
  to_port                      = local.api_port
}

resource "aws_vpc_security_group_egress_rule" "machine_all" {
  security_group_id = aws_security_group.machine.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

resource "aws_security_group" "db" {
  name        = "${local.name}-db"
  description = "Euron prod database: Postgres from the machine only"
  vpc_id      = aws_vpc.this.id
  tags        = { Name = "${local.name}-db" }
}

resource "aws_vpc_security_group_ingress_rule" "db_from_machine" {
  security_group_id            = aws_security_group.db.id
  referenced_security_group_id = aws_security_group.machine.id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

# ── images, test files, secrets, logs ────────────────────────────────────────
resource "aws_ecr_repository" "image" {
  for_each             = toset(local.images)
  name                 = each.key
  image_tag_mutability = "IMMUTABLE"
  force_delete         = var.teardown
  image_scanning_configuration { scan_on_push = true }
}

resource "aws_ecr_lifecycle_policy" "image" {
  for_each   = aws_ecr_repository.image
  repository = each.value.name
  policy = jsonencode({ rules = [{
    rulePriority = 1, description = "keep the last 5 images",
    selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 5 },
    action       = { type = "expire" }
  }] })
}

resource "aws_s3_bucket" "objects" {
  bucket        = "babblebots-${local.name}-objects"
  force_destroy = var.teardown
}

resource "aws_s3_bucket_versioning" "objects" {
  bucket = aws_s3_bucket.objects.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "objects" {
  bucket = aws_s3_bucket.objects.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

resource "aws_s3_bucket_public_access_block" "objects" {
  bucket                  = aws_s3_bucket.objects.id
  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
}

# ponytail: SSM SecureString (free) rather than Secrets Manager ($0.40 each);
# the values also sit in the Terraform state, which is why that bucket is
# private and encrypted. Move to Secrets Manager with rotation if needed.
resource "random_password" "secret" {
  for_each = toset(local.secrets)
  length   = 48
  special  = false # letters and digits only: safe inside a database URL
  # create-admin refuses a password without upper case, lower case and a digit.
  min_lower   = 1
  min_upper   = 1
  min_numeric = 1
}

resource "aws_ssm_parameter" "secret" {
  for_each = toset(local.secrets)
  name     = "/${local.name}/${each.key}"
  type     = "SecureString"
  value    = random_password.secret[each.key].result
}

# Not a secret. It lives next to the secrets so render-env.sh picks it up with them
# and nobody has to paste an endpoint into a file.
resource "aws_ssm_parameter" "db_host" {
  name  = "/${local.name}/DB_HOST"
  type  = "String"
  value = aws_db_instance.this.address
}

resource "aws_cloudwatch_log_group" "this" {
  name              = "/euron/prod"
  retention_in_days = 30
}

# ── the database: RDS Postgres 16, private, encrypted, 7 days of backups ─────
resource "aws_db_subnet_group" "this" {
  name       = local.name
  subnet_ids = [for s in aws_subnet.private : s.id]
}

# TLS is required by the server as well as by the client's DATABASE_URL.
resource "aws_db_parameter_group" "this" {
  name   = local.name
  family = "postgres16"
  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }
}

resource "aws_db_instance" "this" {
  identifier                 = local.name
  engine                     = "postgres"
  engine_version             = "16"
  instance_class             = "db.t4g.micro"
  allocated_storage          = 20
  storage_type               = "gp3"
  storage_encrypted          = true
  db_name                    = "codejudge"
  username                   = "codejudge"
  password                   = random_password.secret["POSTGRES_PASSWORD"].result
  db_subnet_group_name       = aws_db_subnet_group.this.name
  parameter_group_name       = aws_db_parameter_group.this.name
  vpc_security_group_ids     = [aws_security_group.db.id]
  publicly_accessible        = false
  multi_az                   = false
  backup_retention_period    = 7
  copy_tags_to_snapshot      = true
  auto_minor_version_upgrade = true
  deletion_protection        = !var.teardown
  skip_final_snapshot        = false
  final_snapshot_identifier  = "${local.name}-final"
  tags                       = { Name = local.name }
}

# ── the machine's role: only Euron's own things ──────────────────────────────
resource "aws_iam_role" "machine" {
  name = local.name
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sts:AssumeRole",
    Principal = { Service = "ec2.amazonaws.com" } }]
  })
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.machine.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "machine" {
  name = local.name
  role = aws_iam_role.machine.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "ecr:GetAuthorizationToken", Resource = "*" },
      { Effect = "Allow",
        Action = ["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:BatchCheckLayerAvailability"],
      Resource = [for r in aws_ecr_repository.image : r.arn] },
      { Effect = "Allow", Action = ["s3:ListBucket"], Resource = aws_s3_bucket.objects.arn },
      { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"],
      Resource = "${aws_s3_bucket.objects.arn}/*" },
      { Effect = "Allow", Action = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"],
      Resource = "arn:aws:ssm:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:parameter/${local.name}/*" },
      { Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"],
      Resource = "${aws_cloudwatch_log_group.this.arn}:*" },
    ]
  })
}

resource "aws_iam_instance_profile" "machine" {
  name = local.name
  role = aws_iam_role.machine.name
}

# ── the machine ──────────────────────────────────────────────────────────────
resource "aws_instance" "machine" {
  ami                         = data.aws_ssm_parameter.al2023_arm64.value
  instance_type               = var.instance_type
  subnet_id                   = aws_subnet.public[var.machine_az].id
  vpc_security_group_ids      = [aws_security_group.machine.id]
  iam_instance_profile        = aws_iam_instance_profile.machine.name
  associate_public_ip_address = true # no NAT gateway: this is how it reaches ECR, SSM and S3

  # IMDSv2 only. Hop limit 2 because the api container needs the role for S3;
  # the judge sits on an internal Docker network with no route to the metadata address.
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 40
    encrypted   = true
    tags        = { Name = local.name, snapshot = "nightly" }
  }

  user_data = <<-EOT
    #!/bin/bash
    set -euxo pipefail
    dnf install -y docker
    systemctl enable --now docker
    mkdir -p /usr/local/lib/docker/cli-plugins /opt/euron
    curl -fsSL "https://github.com/docker/compose/releases/download/v2.40.3/docker-compose-linux-aarch64" \
      -o /usr/local/lib/docker/cli-plugins/docker-compose
    chmod +x /usr/local/lib/docker/cli-plugins/docker-compose
  EOT

  lifecycle { ignore_changes = [ami, user_data] } # a new AMI must not replace the machine
  tags = { Name = local.name }
}

# ── the load balancer: the only public entrance ──────────────────────────────
resource "aws_lb" "this" {
  name                       = local.name
  load_balancer_type         = "application"
  security_groups            = [aws_security_group.alb.id]
  subnets                    = [for s in aws_subnet.public : s.id]
  drop_invalid_header_fields = true
  tags                       = { Name = local.name }
}

resource "aws_lb_target_group" "api" {
  name        = local.name
  vpc_id      = aws_vpc.this.id
  target_type = "instance"
  protocol    = "HTTP"
  port        = local.api_port
  # The API holds no per-connection state worth draining for long.
  deregistration_delay = 30
  health_check {
    path                = "/healthz"
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }
}

resource "aws_lb_target_group_attachment" "machine" {
  target_group_arn = aws_lb_target_group.api.arn
  target_id        = aws_instance.machine.id
  port             = local.api_port
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.this.arn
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
  load_balancer_arn = aws_lb.this.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = data.aws_acm_certificate.wildcard.arn
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.api.arn
  }
}

# The judge's /internal/* and Prometheus' /metrics are for the Docker network only.
# Caddy did this on staging. The load balancer matches after URI normalization (so
# /%6Detrics is /metrics), but it leaves an encoded slash alone and the API decodes
# it: /internal%2Fjudge would slip past "/internal/*". The trailing * closes that.
# No API route starts with /internal or /metrics except the two being hidden.
resource "aws_lb_listener_rule" "private_paths" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 1
  action {
    type = "fixed-response"
    fixed_response {
      content_type = "text/plain"
      message_body = "not found"
      status_code  = "404"
    }
  }
  condition {
    path_pattern { values = ["/internal*", "/metrics*"] }
  }
}

# ── nightly disk snapshot, kept 14 days ──────────────────────────────────────
resource "aws_iam_role" "dlm" {
  name = "${local.name}-dlm"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sts:AssumeRole",
    Principal = { Service = "dlm.amazonaws.com" } }]
  })
}

resource "aws_iam_role_policy_attachment" "dlm" {
  role       = aws_iam_role.dlm.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSDataLifecycleManagerServiceRole"
}

resource "aws_dlm_lifecycle_policy" "nightly" {
  description        = "Euron prod nightly snapshot"
  execution_role_arn = aws_iam_role.dlm.arn
  state              = "ENABLED"
  policy_details {
    resource_types = ["VOLUME"]
    target_tags    = { snapshot = "nightly" }
    schedule {
      name = "nightly"
      create_rule {
        interval      = 24
        interval_unit = "HOURS"
        times         = ["20:30"] # 02:00 IST
      }
      retain_rule { count = 14 }
      copy_tags = true
      # Snapshots outlive the volume and Terraform does not track them: tag them so teardown can find them.
      tags_to_add = { project = "euron", env = "prod" }
    }
  }
}
