terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = "ap-northeast-2"
}

# ==========================================
# 1. 변수 및 기존 리소스 조회 (terraform.tfvars에서 값 주입)
# ==========================================
variable "project_name" {
  description = "모든 AWS 리소스 이름에 붙을 프로젝트 접두사"
  type        = string
}

variable "domain_name" {
  description = "팀원 개인 도메인 (예: example.shop)"
  type        = string
}

variable "acm_cert_arn_us_east_1" {
  description = "CloudFront용 미국 동부(us-east-1) ACM 인증서 ARN"
  type        = string
}

variable "db_name" {
  description = "생성할 데이터베이스 이름"
  type        = string
  default     = "hotel_db"
}

variable "db_username" {
  description = "RDS 관리자 아이디"
  type        = string
}

variable "db_password" {
  description = "RDS 관리자 비밀번호 (8자 이상)"
  type        = string
  sensitive   = true
}

variable "secret_key" {
  description = "웹 앱 세션 암호화용 고정 키"
  type        = string
  sensitive   = true
}

variable "docker_image" {
  description = "배포할 웹 애플리케이션 Docker 이미지"
  type        = string
}

variable "desired_capacity" {
  description = "Auto Scaling으로 유지할 웹 서버(EC2) 개수"
  type        = number
  default     = 2
}

# 최신 Amazon Linux 2023 AMI 자동 조회
data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["al2023-ami-2023.*-x86_64"]
  }
}

# 팀원 각자의 Route 53 호스팅 영역 자동 조회
data "aws_route53_zone" "main" {
  name         = "${var.domain_name}."
  private_zone = false
}

# 서울 리전(ap-northeast-2)에 발급된 ALB용 ACM 인증서 자동 조회
data "aws_acm_certificate" "alb_cert" {
  domain      = var.domain_name
  statuses    = ["ISSUED"]
  most_recent = true
}

# CloudFront 전용 관리형 접두사 목록 조회
data "aws_ec2_managed_prefix_list" "cloudfront" {
  name = "com.amazonaws.global.cloudfront.origin-facing"
}

# ==========================================
# 2. VPC 및 네트워크 (IGW, NAT, 라우팅 테이블)
# ==========================================
resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = "${var.project_name}-VPC" }
}

# Public 서브넷 (ALB, NAT Gateway)
resource "aws_subnet" "public_1" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = "ap-northeast-2a"
  map_public_ip_on_launch = true
  tags                    = { Name = "${var.project_name}-PublicSN1" }
}

resource "aws_subnet" "public_2" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.2.0/24"
  availability_zone       = "ap-northeast-2c"
  map_public_ip_on_launch = true
  tags                    = { Name = "${var.project_name}-PublicSN2" }
}

# Private App 서브넷 (ASG WebServer)
resource "aws_subnet" "private_1" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.3.0/24"
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "${var.project_name}-PrivateSN1" }
}

resource "aws_subnet" "private_2" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.4.0/24"
  availability_zone = "ap-northeast-2c"
  tags              = { Name = "${var.project_name}-PrivateSN2" }
}

# Private DB 서브넷 (RDS)
resource "aws_subnet" "private_db_1" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.5.0/24"
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "${var.project_name}-PrivateDBSN1" }
}

resource "aws_subnet" "private_db_2" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.6.0/24"
  availability_zone = "ap-northeast-2c"
  tags              = { Name = "${var.project_name}-PrivateDBSN2" }
}

# Internet Gateway
resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "${var.project_name}-IGW" }
}

# NAT Gateway
resource "aws_eip" "nat_eip" {
  domain = "vpc"
  tags   = { Name = "${var.project_name}-NAT-EIP" }
}

resource "aws_nat_gateway" "nat" {
  allocation_id = aws_eip.nat_eip.id
  subnet_id     = aws_subnet.public_1.id
  tags          = { Name = "${var.project_name}-NAT" }

  depends_on = [aws_internet_gateway.igw]
}

# 라우팅 테이블
resource "aws_route_table" "public_rt" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id
  }
  tags = { Name = "${var.project_name}-PublicRT" }
}

resource "aws_route_table" "private_rt" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.nat.id
  }
  tags = { Name = "${var.project_name}-PrivateRT" }
}

resource "aws_route_table" "private_db_rt" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "${var.project_name}-PrivateDBRT" }
}

resource "aws_route_table_association" "pub_1" {
  subnet_id      = aws_subnet.public_1.id
  route_table_id = aws_route_table.public_rt.id
}

resource "aws_route_table_association" "pub_2" {
  subnet_id      = aws_subnet.public_2.id
  route_table_id = aws_route_table.public_rt.id
}

resource "aws_route_table_association" "priv_1" {
  subnet_id      = aws_subnet.private_1.id
  route_table_id = aws_route_table.private_rt.id
}

resource "aws_route_table_association" "priv_2" {
  subnet_id      = aws_subnet.private_2.id
  route_table_id = aws_route_table.private_rt.id
}

resource "aws_route_table_association" "priv_db_1" {
  subnet_id      = aws_subnet.private_db_1.id
  route_table_id = aws_route_table.private_db_rt.id
}

resource "aws_route_table_association" "priv_db_2" {
  subnet_id      = aws_subnet.private_db_2.id
  route_table_id = aws_route_table.private_db_rt.id
}

# ==========================================
# 3. 보안 그룹 (CloudFront -> ALB -> Web -> RDS)
# ==========================================
resource "aws_security_group" "alb_sg" {
  name        = "${var.project_name}-ALB-SG"
  description = "Allow HTTPS only from CloudFront"
  vpc_id      = aws_vpc.main.id

  ingress {
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    prefix_list_ids = [data.aws_ec2_managed_prefix_list.cloudfront.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${var.project_name}-ALB-SG" }
}

resource "aws_security_group" "web_sg" {
  name        = "${var.project_name}-Web-SG"
  description = "Allow HTTP only from ALB"
  vpc_id      = aws_vpc.main.id

  ingress {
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

  tags = { Name = "${var.project_name}-Web-SG" }
}

resource "aws_security_group" "rds_sg" {
  name        = "${var.project_name}-RDS-SG"
  description = "Allow MariaDB only from WebServer"
  vpc_id      = aws_vpc.main.id

  ingress {
    from_port       = 3306
    to_port         = 3306
    protocol        = "tcp"
    security_groups = [aws_security_group.web_sg.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${var.project_name}-RDS-SG" }
}

# ==========================================
# 4. IAM 역할 (SSM Session Manager 접속용)
# ==========================================
resource "aws_iam_role" "ssm_role" {
  name = "${var.project_name}-SSM-Role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ssm_policy" {
  role       = aws_iam_role.ssm_role.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "ssm_profile" {
  name = "${var.project_name}-SSM-Profile"
  role = aws_iam_role.ssm_role.name
}

# ==========================================
# 5. 컴퓨팅 (ALB HTTPS, Launch Template, ASG)
# ==========================================
resource "aws_lb" "alb" {
  name               = "${lower(var.project_name)}-alb"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb_sg.id]
  subnets            = [aws_subnet.public_1.id, aws_subnet.public_2.id]

  tags = { Name = "${var.project_name}-ALB" }
}

resource "aws_lb_target_group" "tg" {
  name     = "${lower(var.project_name)}-tg"
  port     = 80
  protocol = "HTTP"
  vpc_id   = aws_vpc.main.id

  health_check {
    path                = "/"
    protocol            = "HTTP"
    matcher             = "200"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 5
    unhealthy_threshold = 2
  }

  tags = { Name = "${var.project_name}-TG" }
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.alb.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = data.aws_acm_certificate.alb_cert.arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.tg.arn
  }
}

resource "aws_launch_template" "web_lt" {
  name_prefix   = "${var.project_name}-LT-"
  image_id      = data.aws_ami.al2023.id
  instance_type = "t3.micro"

  iam_instance_profile {
    name = aws_iam_instance_profile.ssm_profile.name
  }

  network_interfaces {
    associate_public_ip_address = false
    security_groups             = [aws_security_group.web_sg.id]
  }

  user_data = base64encode(<<-EOF
              #!/bin/bash
              dnf -y install mariadb105 docker
              systemctl enable --now docker

              # 1. 환경 변수 파일 생성
              cat << ENVEOF > /root/.env
              DB_HOST=${aws_db_instance.rds.address}
              DB_PORT=3306
              DB_USER=${aws_db_instance.rds.username}
              DB_PASSWORD=${var.db_password}
              DB_NAME=${aws_db_instance.rds.db_name}
              SECRET_KEY=${var.secret_key}
              ENVEOF
              chmod 600 /root/.env

              # 2. RDS 연결 대기
              until MYSQL_PWD='${var.db_password}' mariadb --ssl -h "${aws_db_instance.rds.address}" -P 3306 -u "${aws_db_instance.rds.username}" -e "SELECT 1;" >/dev/null 2>&1; do
                sleep 5
              done

              # 3. 호텔 DB 테이블 및 초기 객실 데이터 생성
              MYSQL_PWD='${var.db_password}' mariadb \
                --ssl \
                -h "${aws_db_instance.rds.address}" \
                -P 3306 \
                -u "${aws_db_instance.rds.username}" \
                "${aws_db_instance.rds.db_name}" \
                -e "CREATE TABLE IF NOT EXISTS users (
                      id INT AUTO_INCREMENT PRIMARY KEY,
                      username VARCHAR(50) NOT NULL UNIQUE,
                      password VARCHAR(255) NOT NULL,
                      created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                    );
                    CREATE TABLE IF NOT EXISTS rooms (
                      id INT AUTO_INCREMENT PRIMARY KEY,
                      room_type VARCHAR(50) NOT NULL UNIQUE,
                      price INT NOT NULL,
                      stock INT NOT NULL DEFAULT 0
                    );
                    CREATE TABLE IF NOT EXISTS reservations (
                      id INT AUTO_INCREMENT PRIMARY KEY,
                      user_id INT NOT NULL,
                      room_id INT NOT NULL,
                      check_in DATE NOT NULL,
                      check_out DATE NOT NULL,
                      guests INT NOT NULL DEFAULT 2,
                      created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
                      FOREIGN KEY (user_id) REFERENCES users(id),
                      FOREIGN KEY (room_id) REFERENCES rooms(id)
                    );
                    INSERT IGNORE INTO rooms (room_type, price, stock) VALUES
                      ('Standard Room', 120000, 5),
                      ('Deluxe Room', 180000, 3),
                      ('Suite Room', 350000, 1);"

              # 4. 호텔 웹 컨테이너 실행
              docker run -d \
                --name hotel-web \
                --restart unless-stopped \
                -p 80:5000 \
                --env-file /root/.env \
                ${var.docker_image}
              EOF
  )
}

resource "aws_autoscaling_group" "asg" {
  name                = "${var.project_name}-ASG"
  min_size            = 1
  max_size            = 2
  desired_capacity    = var.desired_capacity
  vpc_zone_identifier = [aws_subnet.private_1.id, aws_subnet.private_2.id]
  target_group_arns   = [aws_lb_target_group.tg.arn]
  health_check_type   = "EC2"

  launch_template {
    id      = aws_launch_template.web_lt.id
    version = "$Latest"
  }

  tag {
    key                 = "Name"
    value               = "${var.project_name}-WebServer"
    propagate_at_launch = true
  }

  depends_on = [aws_nat_gateway.nat]
}

# ==========================================
# 6. 데이터베이스 (RDS MariaDB)
# ==========================================
resource "aws_db_subnet_group" "rds_subnet_group" {
  name       = "${lower(var.project_name)}-rds-subnet-group"
  subnet_ids = [aws_subnet.private_db_1.id, aws_subnet.private_db_2.id]

  tags = { Name = "${var.project_name}-RDS-SubnetGroup" }
}

resource "aws_db_instance" "rds" {
  identifier             = "${lower(var.project_name)}-rds"
  engine                 = "mariadb"
  engine_version         = "11.8.9"
  instance_class         = "db.t4g.micro"
  allocated_storage      = 20
  storage_type           = "gp2"
  storage_encrypted      = true
  db_name                = var.db_name
  username               = var.db_username
  password               = var.db_password
  port                   = 3306
  multi_az               = false
  publicly_accessible    = false
  db_subnet_group_name   = aws_db_subnet_group.rds_subnet_group.name
  vpc_security_group_ids = [aws_security_group.rds_sg.id]
  skip_final_snapshot    = true

  tags = { Name = "${var.project_name}-RDS" }
}

# ==========================================
# 7. Route 53 (origin) & CloudFront (https-only)
# ==========================================
resource "aws_route53_record" "origin_alias" {
  zone_id = data.aws_route53_zone.main.zone_id
  name    = "origin.${var.domain_name}"
  type    = "A"

  alias {
    name                   = aws_lb.alb.dns_name
    zone_id                = aws_lb.alb.zone_id
    evaluate_target_health = true
  }
}

resource "aws_cloudfront_distribution" "cf" {
  enabled         = true
  is_ipv6_enabled = true
  comment         = "${var.project_name}-CF"
  aliases         = [var.domain_name]

  origin {
    domain_name = aws_route53_record.origin_alias.fqdn
    origin_id   = "${var.project_name}-ALB-Origin"

    custom_origin_config {
      http_port              = 80
      https_port             = 443
      origin_protocol_policy = "https-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }
  }

  default_cache_behavior {
    target_origin_id       = "${var.project_name}-ALB-Origin"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["DELETE", "GET", "HEAD", "OPTIONS", "PATCH", "POST", "PUT"]
    cached_methods         = ["GET", "HEAD"]
    compress               = true

    # 동적 웹서버(ALB)용 AWS 관리형 정책 (CachingDisabled + AllViewer)
    cache_policy_id          = "4135ea2d-6df8-44a3-9df3-4b5a84be39ad"
    origin_request_policy_id = "216adef6-5c7f-47e4-b989-5492eafa07d3"
  }

  viewer_certificate {
    acm_certificate_arn      = var.acm_cert_arn_us_east_1
    ssl_support_method       = "sni-only"
    minimum_protocol_version = "TLSv1.2_2021"
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }
}

resource "aws_route53_record" "domain_alias" {
  zone_id = data.aws_route53_zone.main.zone_id
  name    = var.domain_name
  type    = "A"

  alias {
    name                   = aws_cloudfront_distribution.cf.domain_name
    zone_id                = aws_cloudfront_distribution.cf.hosted_zone_id
    evaluate_target_health = false
  }
}

# ==========================================
# 8. 출력값
# ==========================================
output "service_url" {
  description = "최종 HTTPS 웹사이트 접속 주소"
  value       = "https://${var.domain_name}"
}

output "cloudfront_domain_name" {
  value = aws_cloudfront_distribution.cf.domain_name
}

output "alb_dns_name" {
  value = aws_lb.alb.dns_name
}

output "rds_endpoint" {
  value = aws_db_instance.rds.endpoint
}
