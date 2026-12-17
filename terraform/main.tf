# ========================================================================
# 01. Terraform / Provider
# ========================================================================
terraform {
  required_version = ">= 1.4"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.76.0, < 6.0.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

# ========================================================================
# 02. Variables (기존 C:\hotel-config\terraform.tfvars 100% 호환)
# ========================================================================
variable "aws_region" {
  type    = string
  default = "ap-northeast-2"
}

variable "alert_email" {
  type    = string
  default = null
}

variable "web_container_name" {
  type    = string
  default = "hotel-web"
  validation {
    condition     = can(regex("^[A-Za-z0-9][A-Za-z0-9_.-]*$", var.web_container_name))
    error_message = "Use a valid container/pod name."
  }
}

variable "name_prefix" {
  type    = string
  default = "Project"
  validation {
    condition     = can(regex("^[A-Za-z][A-Za-z0-9-]{0,24}$", var.name_prefix))
    error_message = "Use 1-25 letters, digits or hyphens, starting with a letter."
  }
}

variable "log_group_prefix" {
  type    = string
  default = "/project/web"
  validation {
    condition     = can(regex("^/[A-Za-z0-9_./-]+$", var.log_group_prefix))
    error_message = "Use a valid log group prefix starting with /."
  }
}

variable "db_metric_namespace" {
  type    = string
  default = "Project/WEB"
  validation {
    condition     = can(regex("^[A-Za-z0-9][A-Za-z0-9_./-]+$", var.db_metric_namespace)) && !startswith(var.db_metric_namespace, "AWS/")
    error_message = "Use a custom CloudWatch namespace without quotes."
  }
}

variable "create_log_groups" {
  type    = bool
  default = true
}

variable "install_web_agent" {
  type        = bool
  default     = true
  description = "Enable SSM installation on EKS worker nodes. Replaces active CWAgent configuration."
}

variable "attach_cloudwatch_policy" {
  type    = bool
  default = true
}

variable "retain_monitoring_logs" {
  type    = bool
  default = false
}

variable "force_destroy_trail_bucket" {
  type        = bool
  default     = true
  description = "Lab cleanup: true permanently deletes CloudTrail log objects on destroy."
}

variable "db_connection_filter_pattern" {
  type    = string
  default = "\"Can't connect to MySQL server\""
}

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
  description = "EKS Worker Node 개수"
  type        = number
  default     = 2
}

variable "onprem_grafana_user_name" {
  type        = string
  default     = "Project-OnPrem-Grafana-User"
  description = "Dedicated Terraform-managed IAM user; must not already exist outside this state."
}

# VMware Workstation automation: execute Terraform on the Windows host.
variable "vmware_template_vmx" {
  type        = string
  description = "Absolute path of powered-off Rocky Linux template VMX."
}

variable "vmware_target_vmx" {
  type        = string
  description = "Absolute path of NEW clone VMX in its own new directory."
}

variable "vmware_vmrun" {
  type    = string
  default = "C:/Program Files (x86)/VMware/VMware Workstation/vmrun.exe"
}

variable "vmware_ssh_user" {
  type    = string
  default = "devops"
  validation {
    condition     = can(regex("^[a-z_][a-z0-9_-]*$", var.vmware_ssh_user))
    error_message = "Use a valid Linux username."
  }
}

variable "vmware_ssh_private_key" {
  type        = string
  description = "Absolute path to a Windows SSH private key; generated if missing. Never commit key."
}

variable "vmware_guest_root_password" {
  type      = string
  sensitive = true
  nullable  = false
  validation {
    condition     = length(var.vmware_guest_root_password) > 0 && !can(regex("[\r\n]", var.vmware_guest_root_password))
    error_message = "Enter the existing Rocky root login password (not Grafana password)."
  }
}

variable "grafana_admin_password" {
  type      = string
  sensitive = true
  validation {
    condition     = length(var.grafana_admin_password) >= 12 && !can(regex("[\r\n]", var.grafana_admin_password))
    error_message = "Use at least 12 characters without line breaks."
  }
}

# ========================================================================
# 03. Data Sources
# ========================================================================
data "aws_caller_identity" "current" {}
data "aws_region" "current" {}
data "aws_partition" "current" {}

# DR Bastion EC2용 최신 Amazon Linux 2023 AMI 자동 조회
data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["al2023-ami-2023.*-x86_64"]
  }
}

data "aws_route53_zone" "main" {
  name         = "${var.domain_name}."
  private_zone = false
}

data "aws_acm_certificate" "alb_cert" {
  domain      = var.domain_name
  statuses    = ["ISSUED"]
  most_recent = true
}

data "aws_ec2_managed_prefix_list" "cloudfront" {
  name = "com.amazonaws.global.cloudfront.origin-facing"
}

locals {
  eks_cluster_name      = "${lower(var.project_name)}-eks"
  eks_internal_asg_name = aws_eks_node_group.workers.resources[0].autoscaling_groups[0].name
}

# ========================================================================
# 04. VPC 및 네트워크 (EKS 서브넷 태그 포함)
# ========================================================================
resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = "${var.project_name}-VPC" }
}

# Public 서브넷 (ALB, NAT Gateway, DR Bastion)
resource "aws_subnet" "public_1" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = "${var.aws_region}a"
  map_public_ip_on_launch = true
  tags = {
    Name                                              = "${var.project_name}-PublicSN1"
    "kubernetes.io/role/elb"                          = "1"
    "kubernetes.io/cluster/${local.eks_cluster_name}" = "shared"
  }
}

resource "aws_subnet" "public_2" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.2.0/24"
  availability_zone       = "${var.aws_region}c"
  map_public_ip_on_launch = true
  tags = {
    Name                                              = "${var.project_name}-PublicSN2"
    "kubernetes.io/role/elb"                          = "1"
    "kubernetes.io/cluster/${local.eks_cluster_name}" = "shared"
  }
}

# Private App 서브넷 (EKS Worker Nodes)
resource "aws_subnet" "private_1" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.3.0/24"
  availability_zone = "${var.aws_region}a"
  tags = {
    Name                                              = "${var.project_name}-PrivateSN1"
    "kubernetes.io/role/internal-elb"                 = "1"
    "kubernetes.io/cluster/${local.eks_cluster_name}" = "shared"
  }
}

resource "aws_subnet" "private_2" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.4.0/24"
  availability_zone = "${var.aws_region}c"
  tags = {
    Name                                              = "${var.project_name}-PrivateSN2"
    "kubernetes.io/role/internal-elb"                 = "1"
    "kubernetes.io/cluster/${local.eks_cluster_name}" = "shared"
  }
}

# Private DB 서브넷 (RDS)
resource "aws_subnet" "private_db_1" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.5.0/24"
  availability_zone = "${var.aws_region}a"
  tags              = { Name = "${var.project_name}-PrivateDBSN1" }
}

resource "aws_subnet" "private_db_2" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.0.6.0/24"
  availability_zone = "${var.aws_region}c"
  tags              = { Name = "${var.project_name}-PrivateDBSN2" }
}

resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "${var.project_name}-IGW" }
}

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

# ========================================================================
# 05. 보안 그룹 (CloudFront -> ALB(443) -> EKS Node(30080) -> RDS(3306))
# ========================================================================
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

# EKS 노드 간/컨트롤플레인 내부 통신은 eks_lt에 함께 연결되는 cluster_security_group_id가 담당.
# web_sg에는 ALB -> NodePort 30080 규칙만 유지하여 Lambda SG 자동 복구와 오탐 충돌 방지.
resource "aws_security_group" "web_sg" {
  name        = "${var.project_name}-EKS-Node-SG"
  description = "Allow NodePort 30080 only from ALB"
  vpc_id      = aws_vpc.main.id

  ingress {
    from_port       = 30080
    to_port         = 30080
    protocol        = "tcp"
    security_groups = [aws_security_group.alb_sg.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${var.project_name}-EKS-Node-SG" }
}

resource "aws_security_group" "rds_sg" {
  name        = "${var.project_name}-RDS-SG"
  description = "Allow MariaDB only from EKS Worker Nodes and DR Bastion"
  vpc_id      = aws_vpc.main.id

  ingress {
    from_port = 3306
    to_port   = 3306
    protocol  = "tcp"
    security_groups = concat(
      [aws_security_group.web_sg.id, aws_eks_cluster.main.vpc_config[0].cluster_security_group_id],
      aws_security_group.dr_bastion[*].id
    )
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${var.project_name}-RDS-SG" }
}

# ========================================================================
# 06. IAM 역할 (DR Bastion SSM Role / EKS Cluster Role / EKS Node Role)
# ========================================================================
# DR Bastion 전용 최소 권한 SSM 역할 (dr.tf 호환)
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

# EKS Control Plane 역할
resource "aws_iam_role" "eks_cluster_role" {
  name = "${var.project_name}-EKS-Cluster-Role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "eks.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "eks_cluster_policy" {
  role       = aws_iam_role.eks_cluster_role.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

# EKS Worker Node 역할 (SSM + CloudWatch Agent 포함)
resource "aws_iam_role" "eks_node_role" {
  name = "${var.project_name}-EKS-Node-Role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "eks_node_policies" {
  for_each = toset([
    "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy",
    "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy",
    "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly",
    "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
  ])
  role       = aws_iam_role.eks_node_role.name
  policy_arn = each.value
}

resource "aws_iam_role_policy_attachment" "web_cloudwatch" {
  count      = var.attach_cloudwatch_policy ? 1 : 0
  role       = aws_iam_role.eks_node_role.name
  policy_arn = "arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy"
}

# ========================================================================
# 07. Amazon EKS Cluster & Managed Node Group (t3.small)
# ========================================================================
resource "aws_eks_cluster" "main" {
  name     = local.eks_cluster_name
  role_arn = aws_iam_role.eks_cluster_role.arn

  access_config {
    authentication_mode                         = "API_AND_CONFIG_MAP"
    bootstrap_cluster_creator_admin_permissions = true
  }

  vpc_config {
    subnet_ids              = [aws_subnet.private_1.id, aws_subnet.private_2.id]
    security_group_ids      = [aws_security_group.web_sg.id]
    endpoint_private_access = true
    endpoint_public_access  = true
  }

  depends_on = [
    aws_iam_role_policy_attachment.eks_cluster_policy,
    aws_route_table_association.priv_1,
    aws_route_table_association.priv_2
  ]
}

resource "aws_launch_template" "eks_lt" {
  name_prefix = "${var.project_name}-EKS-LT-"
  vpc_security_group_ids = [
    aws_security_group.web_sg.id,
    aws_eks_cluster.main.vpc_config[0].cluster_security_group_id
  ]

  tag_specifications {
    resource_type = "instance"
    tags = {
      Name = "${var.project_name}-EKS-Worker"
    }
  }
}

resource "aws_eks_node_group" "workers" {
  cluster_name    = aws_eks_cluster.main.name
  node_group_name = "${lower(var.project_name)}-workers"
  node_role_arn   = aws_iam_role.eks_node_role.arn
  subnet_ids      = [aws_subnet.private_1.id, aws_subnet.private_2.id]
  instance_types  = ["t3.small"]
  ami_type        = "AL2023_x86_64_STANDARD"

  launch_template {
    id      = aws_launch_template.eks_lt.id
    version = aws_launch_template.eks_lt.latest_version
  }

  scaling_config {
    desired_size = var.desired_capacity
    max_size     = max(3, var.desired_capacity)
    min_size     = 1
  }

  depends_on = [
    aws_iam_role_policy_attachment.eks_node_policies,
    aws_iam_role_policy_attachment.web_cloudwatch
  ]
}

# 향후 스케일아웃되는 EKS 노드에 ProjectMonitoringASG=<실제 ASG명> 태그 자동 전파
resource "aws_autoscaling_group_tag" "eks_monitoring_tag" {
  autoscaling_group_name = local.eks_internal_asg_name

  tag {
    key                 = "ProjectMonitoringASG"
    value               = local.eks_internal_asg_name
    propagate_at_launch = true
  }
}

# 최초 생성된 EKS 워커 노드에도 ProjectMonitoringASG=<실제 ASG명> 태그 부여 (Grafana dashboard.json 100% 호환)
resource "terraform_data" "eks_node_monitoring_tags" {
  triggers_replace = {
    node_group = aws_eks_node_group.workers.id
    asg_name   = local.eks_internal_asg_name
  }

  provisioner "local-exec" {
    interpreter = ["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command"]
    command     = <<-PS
      $ErrorActionPreference = 'Stop'
      $ids = aws ec2 describe-instances `
        --region $env:TF_AWS_REGION `
        --filters "Name=tag:eks:nodegroup-name,Values=$env:TF_NODEGROUP" "Name=instance-state-name,Values=pending,running" `
        --query "Reservations[].Instances[].InstanceId" `
        --output text
      if ($LASTEXITCODE -ne 0) { throw "Failed to query EKS worker instances." }
      $idList = ($ids -split '\s+' | Where-Object { $_ -and $_ -ne 'None' })
      if ($idList.Count -gt 0) {
        aws ec2 create-tags --region $env:TF_AWS_REGION --resources $idList --tags "Key=ProjectMonitoringASG,Value=$env:TF_ASG_NAME"
        if ($LASTEXITCODE -ne 0) { throw "Failed to tag EKS worker instances." }
        Write-Host "[OK] Tagged $($idList.Count) EKS worker node(s) with ProjectMonitoringASG=$($env:TF_ASG_NAME)"
      }
    PS
    environment = {
      TF_AWS_REGION = var.aws_region
      TF_NODEGROUP  = aws_eks_node_group.workers.node_group_name
      TF_ASG_NAME   = local.eks_internal_asg_name
    }
  }

  depends_on = [aws_eks_node_group.workers, aws_autoscaling_group_tag.eks_monitoring_tag]
}

# ========================================================================
# 08. ALB & Target Group (HTTPS 443 -> EKS NodePort 30080)
# ========================================================================
resource "aws_lb" "alb" {
  name               = "${lower(var.project_name)}-alb"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb_sg.id]
  subnets            = [aws_subnet.public_1.id, aws_subnet.public_2.id]

  tags = { Name = "${var.project_name}-ALB" }
}

resource "aws_lb_target_group" "tg" {
  name     = "${lower(var.project_name)}-eks-tg"
  port     = 30080
  protocol = "HTTP"
  vpc_id   = aws_vpc.main.id

  health_check {
    path                = "/"
    protocol            = "HTTP"
    port                = "30080"
    matcher             = "200"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }

  tags = { Name = "${var.project_name}-EKS-TG" }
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

resource "aws_autoscaling_attachment" "eks_alb_attach" {
  autoscaling_group_name = local.eks_internal_asg_name
  lb_target_group_arn    = aws_lb_target_group.tg.arn
}

# ========================================================================
# 09. 데이터베이스 (RDS MariaDB + Hybrid DR ROW Binlog 설정 유지)
# ========================================================================
resource "aws_db_subnet_group" "rds_subnet_group" {
  name       = "${lower(var.project_name)}-rds-subnet-group"
  subnet_ids = [aws_subnet.private_db_1.id, aws_subnet.private_db_2.id]

  tags = { Name = "${var.project_name}-RDS-SubnetGroup" }
}

resource "aws_db_instance" "rds" {
  identifier               = "${lower(var.project_name)}-rds"
  engine                   = "mariadb"
  engine_version           = var.rds_engine_version
  instance_class           = "db.t4g.micro"
  allocated_storage        = 20
  storage_type             = "gp2"
  storage_encrypted        = true
  db_name                  = var.db_name
  username                 = var.db_username
  password                 = var.db_password
  port                     = 3306
  multi_az                 = false
  publicly_accessible      = false
  db_subnet_group_name     = aws_db_subnet_group.rds_subnet_group.name
  vpc_security_group_ids   = [aws_security_group.rds_sg.id]
  backup_retention_period  = 1
  delete_automated_backups = true
  parameter_group_name     = aws_db_parameter_group.hotel.name
  skip_final_snapshot      = true

  tags = { Name = "${var.project_name}-RDS" }
}

# ========================================================================
# 10. Route 53 & CloudFront (HTTPS-Only)
# ========================================================================
resource "aws_route53_record" "origin_alias" {
  allow_overwrite = true
  zone_id         = data.aws_route53_zone.main.zone_id
  name            = "origin.${var.domain_name}"
  type            = "A"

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
    target_origin_id         = "${var.project_name}-ALB-Origin"
    viewer_protocol_policy   = "redirect-to-https"
    allowed_methods          = ["DELETE", "GET", "HEAD", "OPTIONS", "PATCH", "POST", "PUT"]
    cached_methods           = ["GET", "HEAD"]
    compress                 = true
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
  allow_overwrite = true
  zone_id         = data.aws_route53_zone.main.zone_id
  name            = var.domain_name
  type            = "A"

  alias {
    name                   = aws_cloudfront_distribution.cf.domain_name
    zone_id                = aws_cloudfront_distribution.cf.hosted_zone_id
    evaluate_target_health = false
  }
}

resource "aws_route53_record" "domain_alias_ipv6" {
  allow_overwrite = true
  zone_id         = data.aws_route53_zone.main.zone_id
  name            = var.domain_name
  type            = "AAAA"

  alias {
    name                   = aws_cloudfront_distribution.cf.domain_name
    zone_id                = aws_cloudfront_distribution.cf.hosted_zone_id
    evaluate_target_health = false
  }
}

# ========================================================================
# 11. CloudWatch Agent / Log Groups / SSM Association (EKS containerd 대응)
# ========================================================================
locals {
  app_log_group     = "${var.log_group_prefix}/application"
  docker_log_group  = "${var.log_group_prefix}/docker"
  agent_script      = replace(replace(replace(file("${path.module}/scripts/web-monitoring.sh"), "__CONTAINER__", var.web_container_name), "__APP_LOG_GROUP__", local.app_log_group), "__DOCKER_LOG_GROUP__", local.docker_log_group)
  agent_script_hash = sha256(local.agent_script)
  alarm_name_prefix = var.name_prefix == "Project" ? "" : "${var.name_prefix}-"
}

resource "aws_cloudwatch_log_group" "web_application" {
  count             = var.create_log_groups ? 1 : 0
  name              = local.app_log_group
  retention_in_days = 30
  skip_destroy      = var.retain_monitoring_logs
}

resource "aws_cloudwatch_log_group" "web_docker" {
  count             = var.create_log_groups ? 1 : 0
  name              = local.docker_log_group
  retention_in_days = 30
  skip_destroy      = var.retain_monitoring_logs
}

data "aws_cloudwatch_log_group" "existing_application" {
  count = var.create_log_groups ? 0 : 1
  name  = local.app_log_group
}

data "aws_cloudwatch_log_group" "existing_docker" {
  count = var.create_log_groups ? 0 : 1
  name  = local.docker_log_group
}

resource "aws_ssm_association" "web_monitoring" {
  count               = var.install_web_agent ? 1 : 0
  name                = "AWS-RunShellScript"
  association_name    = "${var.name_prefix}-WEB-Monitoring"
  schedule_expression = "rate(1 hour)"
  max_concurrency     = "1"
  max_errors          = "0"

  targets {
    key    = "tag:eks:nodegroup-name"
    values = [aws_eks_node_group.workers.node_group_name]
  }

  parameters = {
    executionTimeout = "900"
    commands = join("\n", [
      "set -eu",
      "install -d -m 0755 /opt/project",
      "if [ -f /opt/project/monitoring-standalone.sha256 ] && [ \"$(cat /opt/project/monitoring-standalone.sha256)\" = '${local.agent_script_hash}' ] && systemctl is-active --quiet amazon-cloudwatch-agent && systemctl is-active --quiet container-runtime-log.service && systemctl is-active --quiet project-web-logrotate.timer; then echo 'Monitoring already configured'; exit 0; fi",
      "printf '%s' '${base64encode(local.agent_script)}' | base64 -d > /opt/project/web-monitoring-standalone.sh",
      "flock -w 120 /opt/project/monitoring.lock bash /opt/project/web-monitoring-standalone.sh",
      "printf '%s' '${local.agent_script_hash}' > /opt/project/monitoring-standalone.sha256"
    ])
  }

  depends_on = [
    aws_eks_node_group.workers,
    aws_sns_topic.project_alert,
    aws_sns_topic_subscription.monitoring_email,
    aws_cloudwatch_log_metric_filter.db_connection,
    aws_cloudwatch_metric_alarm.web_cpu,
    aws_cloudwatch_metric_alarm.web_memory,
    aws_cloudwatch_metric_alarm.web_disk,
    aws_cloudwatch_metric_alarm.web_status,
    aws_cloudwatch_metric_alarm.web_db_connection,
    aws_cloudwatch_metric_alarm.rds_cpu,
    aws_cloudwatch_metric_alarm.rds_memory,
    aws_cloudwatch_metric_alarm.rds_storage,
    aws_cloudwatch_log_group.web_docker,
    data.aws_cloudwatch_log_group.existing_docker,
    aws_iam_role_policy_attachment.web_cloudwatch
  ]
}

# ========================================================================
# 12. CloudWatch Alarms / SNS / RDS Event Subscription
# ========================================================================
resource "aws_sns_topic" "project_alert" {
  name = "${var.name_prefix}-Alert"
}

resource "aws_sns_topic_subscription" "monitoring_email" {
  count     = var.alert_email == null ? 0 : 1
  topic_arn = aws_sns_topic.project_alert.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

resource "aws_sns_topic_policy" "project_alert" {
  arn = aws_sns_topic.project_alert.arn
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "TopicOwnerAccess"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = ["SNS:Publish", "SNS:RemovePermission", "SNS:SetTopicAttributes", "SNS:DeleteTopic", "SNS:ListSubscriptionsByTopic", "SNS:GetTopicAttributes", "SNS:AddPermission", "SNS:Subscribe"]
        Resource  = aws_sns_topic.project_alert.arn
      },
      {
        Sid       = "AllowRDSNotifications"
        Effect    = "Allow"
        Principal = { Service = "events.rds.amazonaws.com" }
        Action    = "sns:Publish"
        Resource  = aws_sns_topic.project_alert.arn
        Condition = {
          StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id }
          ArnLike      = { "aws:SourceArn" = aws_db_instance.rds.arn }
        }
      },
      {
        Sid       = "AllowCloudWatchAlarms"
        Effect    = "Allow"
        Principal = { Service = "cloudwatch.amazonaws.com" }
        Action    = "sns:Publish"
        Resource  = aws_sns_topic.project_alert.arn
        Condition = {
          StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id }
          ArnLike      = { "aws:SourceArn" = "arn:aws:cloudwatch:${var.aws_region}:${data.aws_caller_identity.current.account_id}:alarm:*" }
        }
      }
    ]
  })
}

resource "aws_db_event_subscription" "rds_status_alert" {
  name             = "${var.project_name}-RDS-Status-Alert"
  enabled          = true
  sns_topic        = aws_sns_topic.project_alert.arn
  source_type      = "db-instance"
  source_ids       = [aws_db_instance.rds.identifier]
  event_categories = ["availability", "failure", "notification"]

  depends_on = [aws_sns_topic_policy.project_alert, aws_sns_topic_subscription.monitoring_email]
}

resource "aws_cloudwatch_metric_alarm" "web_cpu" {
  alarm_name          = "${local.alarm_name_prefix}WEB-CPUUtilization-Alarm"
  alarm_description   = "Per-instance EKS worker monitoring (Metrics Insights contributors)"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 80
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.project_alert.arn]

  metric_query {
    id          = "q1"
    period      = 300
    return_data = true
    expression  = <<-SQL
      SELECT AVG(CPUUtilization) FROM SCHEMA("AWS/EC2", InstanceId) WHERE tag.ProjectMonitoringASG = '${local.eks_internal_asg_name}' GROUP BY InstanceId ORDER BY AVG() DESC
    SQL
  }
}

resource "aws_cloudwatch_metric_alarm" "web_memory" {
  alarm_name          = "${local.alarm_name_prefix}WEB-Memory-Alarm"
  alarm_description   = "Per-instance EKS worker memory monitoring (CWAgent)"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 80
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.project_alert.arn]

  metric_query {
    id          = "q1"
    period      = 300
    return_data = true
    expression  = <<-SQL
      SELECT AVG(mem_used_percent) FROM SCHEMA("CWAgent", InstanceId, AutoScalingGroupName) WHERE AutoScalingGroupName = '${local.eks_internal_asg_name}' GROUP BY InstanceId ORDER BY AVG() DESC
    SQL
  }
}

resource "aws_cloudwatch_metric_alarm" "web_disk" {
  alarm_name          = "${local.alarm_name_prefix}WEB-Disk-Alarm"
  alarm_description   = "Per-instance EKS worker disk monitoring (CWAgent)"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 80
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.project_alert.arn]

  metric_query {
    id          = "q1"
    period      = 300
    return_data = true
    expression  = <<-SQL
      SELECT AVG(disk_used_percent) FROM "CWAgent" WHERE AutoScalingGroupName = '${local.eks_internal_asg_name}' AND path = '/' GROUP BY InstanceId ORDER BY AVG() DESC
    SQL
  }
}

resource "aws_cloudwatch_metric_alarm" "web_status" {
  alarm_name          = "${local.alarm_name_prefix}WEB-StatusCheck-Alarm"
  alarm_description   = "Per-instance EKS worker status check monitoring"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  evaluation_periods  = 1
  datapoints_to_alarm = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.project_alert.arn]

  metric_query {
    id          = "q1"
    period      = 60
    return_data = true
    expression  = <<-SQL
      SELECT MAX(StatusCheckFailed) FROM SCHEMA("AWS/EC2", InstanceId) WHERE tag.ProjectMonitoringASG = '${local.eks_internal_asg_name}' GROUP BY InstanceId ORDER BY MAX() DESC
    SQL
  }
}

resource "aws_cloudwatch_log_metric_filter" "db_connection" {
  name           = "DBConnection"
  log_group_name = var.create_log_groups ? aws_cloudwatch_log_group.web_application[0].name : data.aws_cloudwatch_log_group.existing_application[0].name
  pattern        = var.db_connection_filter_pattern

  metric_transformation {
    name          = "DBConnection"
    namespace     = var.db_metric_namespace
    value         = "1"
    default_value = "0"
    unit          = "Count"
  }
}

resource "aws_cloudwatch_metric_alarm" "web_db_connection" {
  alarm_name          = "${local.alarm_name_prefix}WEB-DBConnection-Alarm"
  alarm_description   = "WEB application database connection failure"
  namespace           = var.db_metric_namespace
  metric_name         = "DBConnection"
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 1
  datapoints_to_alarm = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.project_alert.arn]
  depends_on          = [aws_cloudwatch_log_metric_filter.db_connection]
}

resource "aws_cloudwatch_metric_alarm" "rds_cpu" {
  alarm_name          = "${local.alarm_name_prefix}RDS-CPU-Alarm"
  namespace           = "AWS/RDS"
  metric_name         = "CPUUtilization"
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  threshold           = 80
  comparison_operator = "GreaterThanOrEqualToThreshold"
  dimensions          = { DBInstanceIdentifier = aws_db_instance.rds.identifier }
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.project_alert.arn]
}

resource "aws_cloudwatch_metric_alarm" "rds_memory" {
  alarm_name          = "${local.alarm_name_prefix}RDS-Memory-Alarm"
  namespace           = "AWS/RDS"
  metric_name         = "FreeableMemory"
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  threshold           = 104857600
  comparison_operator = "LessThanOrEqualToThreshold"
  dimensions          = { DBInstanceIdentifier = aws_db_instance.rds.identifier }
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.project_alert.arn]
}

resource "aws_cloudwatch_metric_alarm" "rds_storage" {
  alarm_name          = "${local.alarm_name_prefix}RDS-Storage-Alarm"
  namespace           = "AWS/RDS"
  metric_name         = "FreeStorageSpace"
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  threshold           = 2147483648
  comparison_operator = "LessThanOrEqualToThreshold"
  dimensions          = { DBInstanceIdentifier = aws_db_instance.rds.identifier }
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.project_alert.arn]
}

# ========================================================================
# 13. CloudTrail / EventBridge / Lambda 보안 자동화 (EKS 30080 + DR Bastion 반영)
# ========================================================================
locals {
  trail_name    = "${var.name_prefix}-Security-Trail"
  function_name = "${var.name_prefix}-SG-Remediation"
  trail_arn     = "arn:${data.aws_partition.current.partition}:cloudtrail:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:trail/${local.trail_name}"
  vpc_arn       = "arn:${data.aws_partition.current.partition}:ec2:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:vpc/${aws_vpc.main.id}"

  sg_policies = {
    (aws_security_group.web_sg.id) = {
      label   = "EKS-NODE"
      allowed = [{ port = 30080, source_sg_ids = [aws_security_group.alb_sg.id] }]
    }
    (aws_security_group.rds_sg.id) = {
      label = "RDS"
      allowed = [{
        port = 3306
        source_sg_ids = concat(
          [aws_security_group.web_sg.id, aws_eks_cluster.main.vpc_config[0].cluster_security_group_id],
          aws_security_group.dr_bastion[*].id
        )
      }]
    }
  }
}

resource "aws_s3_bucket" "trail" {
  bucket_prefix = "${lower(var.name_prefix)}-ct-"
  force_destroy = var.force_destroy_trail_bucket
}

resource "aws_s3_bucket_public_access_block" "trail" {
  bucket                  = aws_s3_bucket.trail.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "trail" {
  bucket = aws_s3_bucket.trail.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "trail" {
  bucket = aws_s3_bucket.trail.id
  rule {
    id     = "expire-30-days"
    status = "Enabled"
    filter { prefix = "" }
    expiration { days = 30 }
  }
}

resource "aws_s3_bucket_policy" "trail" {
  bucket = aws_s3_bucket.trail.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Sid = "AWSCloudTrailAclCheck", Effect = "Allow", Principal = { Service = "cloudtrail.amazonaws.com" }, Action = "s3:GetBucketAcl", Resource = aws_s3_bucket.trail.arn, Condition = { StringEquals = { "aws:SourceArn" = local.trail_arn } } },
      { Sid = "AWSCloudTrailWrite", Effect = "Allow", Principal = { Service = "cloudtrail.amazonaws.com" }, Action = "s3:PutObject", Resource = "${aws_s3_bucket.trail.arn}/AWSLogs/${data.aws_caller_identity.current.account_id}/*", Condition = { StringEquals = { "aws:SourceArn" = local.trail_arn, "s3:x-amz-acl" = "bucket-owner-full-control" } } }
    ]
  })
}

resource "aws_cloudtrail" "security" {
  name                          = local.trail_name
  s3_bucket_name                = aws_s3_bucket.trail.id
  include_global_service_events = true
  is_multi_region_trail         = true
  enable_logging                = true
  enable_log_file_validation    = true
  event_selector {
    read_write_type                  = "WriteOnly"
    include_management_events        = true
    exclude_management_event_sources = ["kms.amazonaws.com", "rdsdata.amazonaws.com"]
  }
  depends_on = [aws_s3_bucket_policy.trail, aws_s3_bucket_public_access_block.trail, aws_s3_bucket_server_side_encryption_configuration.trail]
}

resource "aws_sns_topic" "security" {
  name         = "${var.name_prefix}-Security-Alert"
  display_name = "SecurityAlert"
}

resource "aws_sns_topic_subscription" "security_email" {
  count     = var.alert_email == null ? 0 : 1
  topic_arn = aws_sns_topic.security.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

resource "aws_iam_role" "lambda" {
  name               = "${var.name_prefix}-Security-Lambda-Role"
  assume_role_policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "lambda.amazonaws.com" } }] })
}

resource "aws_iam_role_policy_attachment" "logs" {
  role       = aws_iam_role.lambda.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_policy" "security" {
  name = "${var.name_prefix}-Security-Lambda-Policy"
  policy = jsonencode({ Version = "2012-10-17", Statement = [
    { Effect = "Allow", Action = ["ec2:DescribeSecurityGroups", "ec2:DescribeSecurityGroupRules"], Resource = "*" },
    { Effect = "Allow", Action = "ec2:RevokeSecurityGroupIngress", Resource = "arn:${data.aws_partition.current.partition}:ec2:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:security-group/*", Condition = { ArnEquals = { "ec2:Vpc" = local.vpc_arn } } },
    { Effect = "Allow", Action = "sns:Publish", Resource = aws_sns_topic.security.arn }
  ] })
}

resource "aws_iam_role_policy_attachment" "security" {
  role       = aws_iam_role.lambda.name
  policy_arn = aws_iam_policy.security.arn
}

resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/${local.function_name}"
  retention_in_days = 30
}

data "archive_file" "lambda" {
  type        = "zip"
  source_file = "${path.module}/scripts/lambda_function.py"
  output_path = "${path.module}/scripts/lambda_deployment.zip"
}

resource "aws_lambda_function" "security" {
  function_name    = local.function_name
  role             = aws_iam_role.lambda.arn
  runtime          = "python3.13"
  handler          = "lambda_function.lambda_handler"
  architectures    = ["x86_64"]
  memory_size      = 128
  timeout          = 30
  filename         = data.archive_file.lambda.output_path
  source_code_hash = data.archive_file.lambda.output_base64sha256
  environment {
    variables = {
      VPC_ID        = aws_vpc.main.id
      SG_POLICIES   = jsonencode(local.sg_policies)
      SNS_TOPIC_ARN = aws_sns_topic.security.arn
    }
  }
  depends_on = [aws_iam_role_policy_attachment.logs, aws_iam_role_policy_attachment.security, aws_cloudwatch_log_group.lambda]
}

resource "aws_cloudwatch_event_rule" "security" {
  name          = "${var.name_prefix}-SG-Change-Detection"
  event_pattern = jsonencode({ source = ["aws.ec2"], "detail-type" = ["AWS API Call via CloudTrail"], detail = { eventSource = ["ec2.amazonaws.com"], eventName = ["AuthorizeSecurityGroupIngress", "ModifySecurityGroupRules"], errorCode = [{ exists = false }] } })
  depends_on    = [aws_cloudtrail.security]
}

resource "aws_lambda_permission" "eventbridge" {
  statement_id  = "AllowEventBridgeInvocation"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.security.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.security.arn
}

resource "aws_cloudwatch_event_target" "lambda" {
  rule       = aws_cloudwatch_event_rule.security.name
  target_id  = "SGRemediation"
  arn        = aws_lambda_function.security.arn
  depends_on = [aws_lambda_permission.eventbridge]
}

# ========================================================================
# 14. On-Premises Grafana IAM & VMware Workstation 연동
# ========================================================================
resource "aws_iam_user" "grafana_onprem" {
  count         = 1
  name          = var.onprem_grafana_user_name
  force_destroy = true
  tags          = { Project = var.name_prefix }
}

resource "aws_iam_user_policy_attachment" "grafana_onprem" {
  for_each   = toset(["CloudWatchReadOnlyAccess", "AmazonEC2ReadOnlyAccess"])
  user       = aws_iam_user.grafana_onprem[0].name
  policy_arn = "arn:aws:iam::aws:policy/${each.value}"
}

resource "aws_iam_access_key" "grafana_onprem" {
  count      = 1
  user       = aws_iam_user.grafana_onprem[0].name
  depends_on = [aws_iam_user_policy_attachment.grafana_onprem]
}

locals {
  vmware_scripts         = abspath("${path.module}/scripts")
  grafana_dashboard_path = "${local.vmware_scripts}/dashboard.json"
  grafana_payload = base64encode(jsonencode({
    access_key     = aws_iam_access_key.grafana_onprem[0].id
    secret_key     = aws_iam_access_key.grafana_onprem[0].secret
    admin_password = var.grafana_admin_password
    region         = var.aws_region
    namespace      = var.db_metric_namespace
  }))
}

resource "terraform_data" "grafana_vm" {
  input = {
    template   = var.vmware_template_vmx
    target     = var.vmware_target_vmx
    vmrun      = var.vmware_vmrun
    script_dir = local.vmware_scripts
  }
  triggers_replace = [var.vmware_template_vmx, var.vmware_target_vmx, var.vmware_vmrun]

  lifecycle {
    precondition {
      condition     = fileexists(var.vmware_template_vmx) && fileexists(var.vmware_vmrun)
      error_message = "Run on the Windows VMware host and check template and vmrun paths."
    }
    precondition {
      condition     = lower(var.vmware_template_vmx) != lower(var.vmware_target_vmx)
      error_message = "Template and target must be different."
    }
  }

  provisioner "local-exec" {
    interpreter = ["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command"]
    command     = "& (Join-Path $env:TF_SCRIPT_DIR 'vmware-grafana.ps1') -Action Create"
    environment = {
      TF_SCRIPT_DIR = self.input.script_dir
      TF_TEMPLATE   = self.input.template
      TF_TARGET     = self.input.target
      TF_VMRUN      = self.input.vmrun
      TF_OWNER      = self.id
    }
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command"]
    command     = "& (Join-Path $env:TF_SCRIPT_DIR 'vmware-grafana.ps1') -Action Destroy"
    environment = {
      TF_SCRIPT_DIR = self.input.script_dir
      TF_TARGET     = self.input.target
      TF_VMRUN      = self.input.vmrun
      TF_OWNER      = self.id
    }
  }
}

resource "terraform_data" "grafana_configuration" {
  triggers_replace = {
    vm             = terraform_data.grafana_vm.id
    payload_hash   = sha256(local.grafana_payload)
    dashboard_hash = filesha256(local.grafana_dashboard_path)
    script_hash    = sha256(join("", [filesha256("${local.vmware_scripts}/vmware-grafana.ps1"), filesha256("${local.vmware_scripts}/grafana-setup.sh")]))
    asg            = local.eks_internal_asg_name
    rds            = aws_db_instance.rds.identifier
    alb            = aws_lb.alb.arn_suffix
    ssh_user       = var.vmware_ssh_user
    ssh_key        = var.vmware_ssh_private_key
  }

  provisioner "local-exec" {
    interpreter = ["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command"]
    command     = "& (Join-Path $env:TF_SCRIPT_DIR 'vmware-grafana.ps1') -Action Configure"
    environment = {
      TF_SCRIPT_DIR          = local.vmware_scripts
      TF_TARGET              = var.vmware_target_vmx
      TF_VMRUN               = var.vmware_vmrun
      TF_OWNER               = terraform_data.grafana_vm.id
      TF_GUEST_ROOT_PASSWORD = var.vmware_guest_root_password
      TF_SSH_USER            = var.vmware_ssh_user
      TF_SSH_KEY             = var.vmware_ssh_private_key
      TF_GRAFANA_PAYLOAD     = local.grafana_payload
      TF_ASG                 = local.eks_internal_asg_name
      TF_RDS                 = aws_db_instance.rds.identifier
      TF_ALB                 = aws_lb.alb.arn_suffix
      TF_REGION              = var.aws_region
      TF_NAMESPACE           = var.db_metric_namespace
    }
  }

  depends_on = [terraform_data.eks_node_monitoring_tags]
}

# ========================================================================
# 15. Outputs
# ========================================================================
output "service_url" {
  description = "최종 HTTPS 웹사이트 접속 주소"
  value       = "https://${var.domain_name}"
}

output "cloudfront_domain_name" { value = aws_cloudfront_distribution.cf.domain_name }
output "alb_dns_name"           { value = aws_lb.alb.dns_name }
output "eks_cluster_name"       { value = aws_eks_cluster.main.name }
output "rds_endpoint"           { value = aws_db_instance.rds.endpoint }
output "rds_address"            { value = aws_db_instance.rds.address }
output "asg_name"               { value = local.eks_internal_asg_name }
output "rds_identifier"         { value = aws_db_instance.rds.identifier }
output "alb_arn_suffix"         { value = aws_lb.alb.arn_suffix }
output "vpc_id"                 { value = aws_vpc.main.id }
output "web_sg_id"              { value = aws_security_group.web_sg.id }
output "alb_sg_id"              { value = aws_security_group.alb_sg.id }
output "rds_sg_id"              { value = aws_security_group.rds_sg.id }
output "aws_region"             { value = var.aws_region }
output "db_metric_namespace"    { value = var.db_metric_namespace }

output "onprem_grafana_user_name" {
  value = try(aws_iam_user.grafana_onprem[0].name, null)
}

output "onprem_grafana_access_key_id" {
  value     = try(aws_iam_access_key.grafana_onprem[0].id, null)
  sensitive = true
}

output "onprem_grafana_secret_access_key" {
  value     = try(aws_iam_access_key.grafana_onprem[0].secret, null)
  sensitive = true
}

output "monitoring_sns_topic_arn" {
  value = aws_sns_topic.project_alert.arn
}

output "web_application_log_group" {
  value = var.create_log_groups ? aws_cloudwatch_log_group.web_application[0].name : data.aws_cloudwatch_log_group.existing_application[0].name
}

output "web_docker_log_group" {
  value = var.create_log_groups ? aws_cloudwatch_log_group.web_docker[0].name : data.aws_cloudwatch_log_group.existing_docker[0].name
}

output "ssm_association_id" {
  value = var.install_web_agent ? aws_ssm_association.web_monitoring[0].association_id : null
}

output "trail_name"                      { value = aws_cloudtrail.security.name }
output "log_bucket"                      { value = aws_s3_bucket.trail.id }
output "lambda_name"                     { value = aws_lambda_function.security.function_name }
output "lambda_log_group"                { value = aws_cloudwatch_log_group.lambda.name }
output "event_rule_name"                 { value = aws_cloudwatch_event_rule.security.name }
output "sns_topic_arn"                   { value = aws_sns_topic.security.arn }
output "security_sns_topic_arn"          { value = aws_sns_topic.security.arn }
output "grafana_dashboard_template_path" { value = "scripts/dashboard.json" }
output "grafana_vm_vmx"                  { value = terraform_data.grafana_vm.output.target }
output "grafana_datasource_uid"          { value = "project-cloudwatch" }
output "grafana_dashboard_uid"           { value = "project-monitoring" }
