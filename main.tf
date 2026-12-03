terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

variable "aws_region" {
  default = "eu-north-1"
}

variable "existing_vpc_id" {
  type    = string
  default = "vpc-08849895826d58374"
}

variable "instance_type" {
  type    = string
  default = "t3.micro"
}

locals {
  common_tags = {
    Owner       = "sathya"
    Environment = "3-tier-ubuntu-ec2-test"
  }
}

data "aws_subnets" "existing" {
  filter {
    name   = "vpc-id"
    values = [var.existing_vpc_id]
  }
}

data "aws_ami" "ubuntu_2404" {
  most_recent = true
  owners      = ["099720109477"]

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }
}

resource "tls_private_key" "linux_key" {
  algorithm = "RSA"
  rsa_bits  = 4096
}

resource "aws_key_pair" "generated_key" {
  key_name   = "three-tier-ubuntu-key"
  public_key = tls_private_key.linux_key.public_key_openssh
}

resource "local_file" "private_key_pem" {
  content         = tls_private_key.linux_key.private_key_pem
  filename        = "${path.module}/three-tier-ubuntu-key.pem"
  file_permission = "0400"
}

# ==========================================
# Chained Security Groups (ALB -> App -> DB)
# ==========================================
resource "aws_security_group" "alb_sg" {
  name        = "3tier-public-alb-sg"
  description = "Allow HTTP from internet"
  vpc_id      = var.existing_vpc_id

  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(local.common_tags, { Name = "alb-sg" })
}

resource "aws_security_group" "app_sg" {
  name        = "3tier-private-app-sg"
  description = "Allow HTTP only from Public ALB"
  vpc_id      = var.existing_vpc_id

  ingress {
    description     = "HTTP from ALB"
    from_port       = 80
    to_port         = 80
    protocol        = "tcp"
    security_groups = [aws_security_group.alb_sg.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(local.common_tags, { Name = "app-sg" })
}

resource "aws_security_group" "db_sg" {
  name        = "3tier-isolated-db-sg"
  description = "Allow PostgreSQL only from App Tier"
  vpc_id      = var.existing_vpc_id

  ingress {
    description     = "PostgreSQL from App Servers"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.app_sg.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(local.common_tags, { Name = "db-sg" })
}

# ==========================================
# Tier 1: Public Application Load Balancer (ALB)
# ==========================================
locals {
  subnet_a = element(sort(data.aws_subnets.existing.ids), 0)
  subnet_b = element(sort(data.aws_subnets.existing.ids), 1)
}

resource "aws_lb" "public_alb" {
  name               = "three-tier-public-alb"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb_sg.id]
  subnets            = [local.subnet_a, local.subnet_b]

  tags = merge(local.common_tags, { Name = "Public-ALB" })
}

resource "aws_lb_target_group" "app_tg" {
  name     = "three-tier-ubuntu-tg"
  port     = 80
  protocol = "HTTP"
  vpc_id   = var.existing_vpc_id

  health_check {
    path                = "/"
    healthy_threshold   = 2
    unhealthy_threshold = 2
    interval            = 15
  }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.public_alb.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app_tg.arn
  }
}

# ==========================================
# Tier 2: App Tier (2 Ubuntu Servers: 1 per Subnet = 4 vCPUs)
# ==========================================
locals {
  app_instance_names = [
    "Ubuntu-App-AZ-A-1",
    "Ubuntu-App-AZ-B-1"
  ]

  app_instance_subnets = [
    local.subnet_a,
    local.subnet_b
  ]
}

resource "aws_instance" "linux_app" {
  count                  = 2
  ami                    = data.aws_ami.ubuntu_2404.id
  instance_type          = var.instance_type
  subnet_id              = element(local.app_instance_subnets, count.index)
  vpc_security_group_ids = [aws_security_group.app_sg.id]
  key_name               = aws_key_pair.generated_key.key_name

  user_data = base64encode(join("\n", [
    "#!/bin/bash",
    "mkdir -p /var/www/html",
    "hostname > /var/www/html/index.html",
    "nohup python3 -m http.server 80 --directory /var/www/html >/dev/null 2>&1 &"
  ]))

  root_block_device {
    volume_size = 8
    volume_type = "gp3"
  }

  tags = merge(local.common_tags, {
    Name = element(local.app_instance_names, count.index)
  })
}

resource "aws_lb_target_group_attachment" "linux_app_attach" {
  count            = 2
  target_group_arn = aws_lb_target_group.app_tg.arn
  target_id        = element(aws_instance.linux_app.*.id, count.index)
  port             = 80
}

# ==========================================
# Tier 3: Isolated DB Tier (EC2 PostgreSQL VM = 2 vCPUs)
# ==========================================
resource "aws_instance" "db_server" {
  ami                         = data.aws_ami.ubuntu_2404.id
  instance_type               = var.instance_type
  subnet_id                   = local.subnet_a
  vpc_security_group_ids      = [aws_security_group.db_sg.id]
  key_name                    = aws_key_pair.generated_key.key_name
  associate_public_ip_address = false

  user_data = base64encode(join("\n", [
    "#!/bin/bash",
    "apt-get update -y && apt-get install -y postgresql",
    "systemctl enable --now postgresql"
  ]))

  root_block_device {
    volume_size = 8
    volume_type = "gp3"
  }

  tags = merge(local.common_tags, {
    Name = "Ubuntu-Isolated-DB-Server"
  })
}

# ==========================================
# Outputs
# ==========================================
output "alb_url" {
  value = "http://${aws_lb.public_alb.dns_name}"
}

output "app_private_ips" {
  value = aws_instance.linux_app.*.private_ip
}

output "db_server_private_ip" {
  value = aws_instance.db_server.private_ip
}
