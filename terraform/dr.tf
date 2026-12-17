# ========================================================================
# 09. Hybrid DR (AWS Bastion + RDS ROW Binlog + On-Premises VMware DR DB)
# ========================================================================
variable "rds_engine_version" {
  type        = string
  default     = "11.8.9"
  description = "RDS MariaDB 11.8.x version available in ap-northeast-2."
  validation {
    condition     = can(regex("^11[.]8[.][0-9]+$", var.rds_engine_version))
    error_message = "Use an available MariaDB 11.8.x version in Seoul."
  }
}

variable "enable_dr" {
  type        = bool
  default     = true
  description = "Enable DR Bastion EC2 and on-premises VMware Rocky 10 MariaDB replica."
}

variable "dr_source_cidr" {
  type        = string
  default     = "192.0.2.1/32"
  description = "Public IPv4 /32 allowed to SSH to DR Bastion (auto-detected by setup-windows.ps1)."
  validation {
    condition     = can(cidrnetmask(var.dr_source_cidr)) && endswith(var.dr_source_cidr, "/32")
    error_message = "Use only the host's public IPv4 /32."
  }
}

variable "dr_trusted_cidrs" {
  type        = list(string)
  default     = []
  description = "Optional extra trusted public IPv4 /32 addresses for DR Bastion SSH."
  validation {
    condition = length(var.dr_trusted_cidrs) <= 10 && alltrue([
      for c in var.dr_trusted_cidrs : can(cidrnetmask(c)) && endswith(c, "/32")
    ])
    error_message = "Use at most 10 explicitly trusted IPv4 /32 addresses."
  }
}

variable "dr_public_key" {
  type        = string
  default     = ""
  description = "SSH public key registered on DR Bastion (auto-detected from hotel-dr-ed25519.pub)."
}

variable "dr_ssh_private_key" {
  type        = string
  default     = ""
  description = "Windows path to dedicated DR SSH private key (auto-generated as ~/.ssh/hotel-dr-ed25519)."
}

variable "vmware_dr_target_vmx" {
  type        = string
  default     = ""
  description = "Absolute path of NEW Hotel-DR-DB clone VMX (auto-detected by setup-windows.ps1)."
}

variable "dr_replication_password" {
  type        = string
  default     = ""
  sensitive   = true
  description = "MariaDB replication user (hotel_dr_repl) password (8-32 printable ASCII chars)."
  validation {
    condition     = var.dr_replication_password == "" || (length(var.dr_replication_password) >= 8 && length(var.dr_replication_password) <= 32 && can(regex("^[ -~]+$", var.dr_replication_password)))
    error_message = "dr_replication_password must be 8-32 printable ASCII characters."
  }
}

# ROW 기반 binlog: 외부 MariaDB의 실시간 복제에 사용
resource "aws_db_parameter_group" "hotel" {
  name   = "${lower(var.project_name)}-mariadb118"
  family = "mariadb11.8"
  parameter {
    name         = "binlog_format"
    value        = "ROW"
    apply_method = "immediate"
  }
}

# 팀원 PC/온프레미스 공인 IPv4 /32에서만 SSH 22 허용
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

# 자동 생성/탐지된 DR 전용 SSH 공개키를 AWS에 등록
resource "aws_key_pair" "dr" {
  count      = var.enable_dr ? 1 : 0
  key_name   = "${var.project_name}-DR-Key"
  public_key = var.dr_public_key
}

# Public Subnet에 배치되는 RDS 접속 전용 중계 서버 (SSM + 제한된 SSH 포트 포워딩)
resource "aws_instance" "dr_bastion" {
  count                       = var.enable_dr ? 1 : 0
  ami                         = data.aws_ami.al2023.id
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.public_1.id
  associate_public_ip_address = true
  vpc_security_group_ids      = [aws_security_group.dr_bastion[0].id]
  key_name                    = aws_key_pair.dr[0].key_name
  iam_instance_profile        = aws_iam_instance_profile.ssm_profile.name

  metadata_options {
    http_tokens = "required"
  }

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

  tags       = { Name = "${var.project_name}-DR-Bastion" }
  depends_on = [aws_route_table_association.pub_1, aws_iam_role_policy_attachment.ssm_policy]
}

# Bastion 고정 공인 IP
resource "aws_eip" "dr" {
  count    = var.enable_dr ? 1 : 0
  domain   = "vpc"
  instance = aws_instance.dr_bastion[0].id
  tags     = { Name = "${var.project_name}-DR-EIP" }
}

locals {
  dr_ansible_dir = "${local.vmware_scripts}/ansible"
  dr_payload = base64encode(jsonencode({
    rds_admin_password = var.db_password
    repl_password      = var.dr_replication_password
  }))
}

# 온프레미스 VMware Rocky 10 DR DB 전용 VM 자동 복제 및 삭제
# depends_on = [terraform_data.grafana_vm] 으로 동일 템플릿 동시 복제 락 충돌 방지
resource "terraform_data" "dr_db_vm" {
  count = var.enable_dr ? 1 : 0

  input = {
    template   = var.vmware_template_vmx
    target     = var.vmware_dr_target_vmx
    vmrun      = var.vmware_vmrun
    script_dir = local.vmware_scripts
  }

  triggers_replace = [var.vmware_template_vmx, var.vmware_dr_target_vmx, var.vmware_vmrun]

  lifecycle {
    precondition {
      condition     = fileexists(var.vmware_template_vmx) && fileexists(var.vmware_vmrun)
      error_message = "Run on the Windows VMware host and check template and vmrun paths."
    }
    precondition {
      condition     = var.vmware_dr_target_vmx != "" && lower(var.vmware_template_vmx) != lower(var.vmware_dr_target_vmx)
      error_message = "DR DB target VMX must be set and differ from the template."
    }
    precondition {
      condition     = lower(var.vmware_target_vmx) != lower(var.vmware_dr_target_vmx)
      error_message = "Grafana VM and DR DB VM target paths must be different."
    }
  }

  provisioner "local-exec" {
    interpreter = ["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command"]
    command     = "& (Join-Path $env:TF_SCRIPT_DIR 'vmware-dr-db.ps1') -Action Create"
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
    command     = "& (Join-Path $env:TF_SCRIPT_DIR 'vmware-dr-db.ps1') -Action Destroy"
    environment = {
      TF_SCRIPT_DIR = self.input.script_dir
      TF_TARGET     = self.input.target
      TF_VMRUN      = self.input.vmrun
      TF_OWNER      = self.id
    }
  }

  depends_on = [terraform_data.grafana_vm]
}

# SSM으로 Bastion 호스트 키 자동 검증 후 Hotel-DR-DB VM에 Ansible(site.yml) 자동 실행
resource "terraform_data" "dr_db_configuration" {
  count = var.enable_dr ? 1 : 0

  lifecycle {
    precondition {
      condition     = length(var.dr_replication_password) >= 8
      error_message = "Set dr_replication_password (8-32 printable ASCII chars) in terraform.tfvars when enable_dr = true."
    }
    precondition {
      condition     = var.dr_ssh_private_key != "" && fileexists(var.dr_ssh_private_key)
      error_message = "DR SSH private key not found. Run setup-windows.ps1 first."
    }
  }

  triggers_replace = {
    vm           = terraform_data.dr_db_vm[0].id
    bastion_id   = aws_instance.dr_bastion[0].id
    bastion_ip   = aws_eip.dr[0].public_ip
    rds_host     = aws_db_instance.rds.address
    rds_id       = aws_db_instance.rds.identifier
    db_name      = var.db_name
    db_user      = var.db_username
    payload_hash = sha256(local.dr_payload)
    script_hash = sha256(join("", [
      filesha256("${local.vmware_scripts}/vmware-dr-db.ps1"),
      filesha256("${local.vmware_scripts}/dr-setup.sh"),
      filesha256("${local.dr_ansible_dir}/site.yml"),
      filesha256("${local.dr_ansible_dir}/files/dr-db.py"),
      filesha256("${local.dr_ansible_dir}/templates/dr-ssh.service.j2"),
    ]))
    ssh_user = var.vmware_ssh_user
    ssh_key  = var.vmware_ssh_private_key
    dr_key   = var.dr_ssh_private_key
  }

  provisioner "local-exec" {
    interpreter = ["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command"]
    command     = "& (Join-Path $env:TF_SCRIPT_DIR 'vmware-dr-db.ps1') -Action Configure"
    environment = {
      TF_SCRIPT_DIR          = local.vmware_scripts
      TF_TARGET              = var.vmware_dr_target_vmx
      TF_VMRUN               = var.vmware_vmrun
      TF_OWNER               = terraform_data.dr_db_vm[0].id
      TF_GUEST_ROOT_PASSWORD = var.vmware_guest_root_password
      TF_SSH_USER            = var.vmware_ssh_user
      TF_SSH_KEY             = var.vmware_ssh_private_key
      TF_DR_SSH_KEY          = var.dr_ssh_private_key
      TF_DR_PAYLOAD          = local.dr_payload
      TF_BASTION_IP          = aws_eip.dr[0].public_ip
      TF_BASTION_ID          = aws_instance.dr_bastion[0].id
      TF_RDS_HOST            = aws_db_instance.rds.address
      TF_RDS_ID              = aws_db_instance.rds.identifier
      TF_DB_NAME             = var.db_name
      TF_DB_USER             = var.db_username
      TF_ASG_NAME            = local.eks_internal_asg_name
      TF_AWS_REGION          = var.aws_region
    }
  }

  depends_on = [
    aws_eip.dr,
    aws_instance.dr_bastion,
    aws_db_instance.rds,
    aws_security_group.rds_sg,
    aws_security_group.dr_bastion,
    aws_eks_node_group.workers,
    terraform_data.dr_db_vm,
  ]
}

output "dr_config" {
  value = {
    enabled    = var.enable_dr
    bastion_ip = var.enable_dr ? aws_eip.dr[0].public_ip : ""
    bastion_id = var.enable_dr ? aws_instance.dr_bastion[0].id : ""
    rds_host   = aws_db_instance.rds.address
    db_name    = var.db_name
    db_user    = var.db_username
    asg_name   = local.eks_internal_asg_name
    rds_id     = aws_db_instance.rds.identifier
  }
}

output "dr_db_vm_vmx" {
  value = var.enable_dr ? terraform_data.dr_db_vm[0].output.target : null
}
