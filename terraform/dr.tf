# [원본 대비 추가] 하이브리드 DR 전용 리소스. 별도 AWS RDS 복제본은 생성하지 않는다.
# RDS 버전 및 DR 활성화, 허용 IP, SSH 공개키 설정.
variable "rds_engine_version" {
  type    = string
  default = "11.8.9"
  validation {
    condition = can(regex("^11[.]8[.][0-9]+$", var.rds_engine_version))
    error_message = "Use an available MariaDB 11.8.x version in Seoul."
  }
}
variable "enable_dr" {
  type    = bool
  default = false
}
variable "dr_source_cidr" {
  type    = string
  default = "192.0.2.1/32"
  validation {
    condition     = can(cidrnetmask(var.dr_source_cidr)) && endswith(var.dr_source_cidr, "/32")
    error_message = "Use only the Rocky server's public IPv4 /32."
  }
}
# dr_ip_mode is consumed by dr.py; Terraform receives a resolved /32.
variable "dr_ip_mode" {
  type    = string
  default = "auto"
  validation {
    condition     = contains(["auto", "manual"], var.dr_ip_mode)
    error_message = "Use auto or manual."
  }
}
variable "dr_trusted_cidrs" {
  type    = list(string)
  default = []
  validation {
    condition = length(var.dr_trusted_cidrs) <= 10 && alltrue([
      for c in var.dr_trusted_cidrs : can(cidrnetmask(c)) && endswith(c, "/32")
    ])
    error_message = "Use at most 10 explicitly trusted IPv4 /32 addresses."
  }
}
variable "dr_public_key" {
  type    = string
  default = ""
}
# ROW 기반 binlog: 외부 MariaDB의 데이터 복제에 사용.
resource "aws_db_parameter_group" "hotel" {
  name   = "${lower(var.project_name)}-mariadb118"
  family = "mariadb11.8"
  parameter {
    name  = "binlog_format"
    value = "ROW"
    apply_method = "immediate"
  }
}
# Rocky의 공인 IPv4 /32에서만 SSH 22 허용.
resource "aws_security_group" "dr_bastion" {
  count       = var.enable_dr ? 1 : 0
  name        = "${var.project_name}-DR-SSH-SG"
  description = "SSH from dedicated Rocky DR host only"
  vpc_id      = aws_vpc.main.id
  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = distinct(concat([var.dr_source_cidr], var.dr_trusted_cidrs))
  }
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
  tags = { Name = "${var.project_name}-DR-SSH-SG" }
}
# 로컬에서 생성한 SSH 공개키를 AWS에 등록.
resource "aws_key_pair" "dr" {
  count      = var.enable_dr ? 1 : 0
  key_name   = "${var.project_name}-DR-Key"
  public_key = var.dr_public_key
}
# RDS 접속 전용 중계 서버: SSM과 제한된 SSH 포워딩 사용.
resource "aws_instance" "dr_bastion" {
  count                       = var.enable_dr ? 1 : 0
  ami                         = data.aws_ami.al2023.id
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.public_1.id
  associate_public_ip_address = true
  vpc_security_group_ids      = [aws_security_group.dr_bastion[0].id]
  key_name                    = aws_key_pair.dr[0].key_name
  iam_instance_profile        = aws_iam_instance_profile.ssm_profile.name
  metadata_options { http_tokens = "required" }
  root_block_device {
    volume_size           = 8
    encrypted             = true
    delete_on_termination = true
  }
  user_data_replace_on_change = true
  user_data = <<-SH
    #!/bin/bash
    set -eu
    cat > /etc/ssh/sshd_config.d/99-hotel-dr.conf <<'CONF'
    PasswordAuthentication no
    AllowTcpForwarding local
    PermitOpen ${aws_db_instance.rds.address}:3306
    GatewayPorts no
    CONF
    sshd -t && systemctl reload sshd
  SH
  tags = { Name = "${var.project_name}-DR-Bastion" }
  depends_on = [aws_route_table_association.pub_1, aws_iam_role_policy_attachment.ssm_policy]
}
# Bastion의 공인 주소 고정. 비용이 발생할 수 있음.
resource "aws_eip" "dr" {
  count    = var.enable_dr ? 1 : 0
  domain   = "vpc"
  instance = aws_instance.dr_bastion[0].id
  tags     = { Name = "${var.project_name}-DR-EIP" }
}
# 연결 정보 자동 수집용 output: 비밀번호는 포함하지 않음.
output "dr_config" {
  value = {
    enabled = var.enable_dr
    bastion_ip = var.enable_dr ? aws_eip.dr[0].public_ip : ""
    bastion_id = var.enable_dr ? aws_instance.dr_bastion[0].id : ""
    rds_host = aws_db_instance.rds.address
    db_name = var.db_name
    db_user = var.db_username
    asg_name = aws_autoscaling_group.asg.name
    rds_id = aws_db_instance.rds.identifier
  }
}
