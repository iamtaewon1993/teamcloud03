# CLOUD HOTEL + Hybrid DR — Rocky Linux 10.3 / 공인 IP 자동 동기화 통합판

원본 `teamcloud03-main.tar`(실제 ZIP) 및 `teamcloud03-main-dr-simple.zip`을 기반으로 한 전체 프로젝트입니다. 원본 리소스 주소, VPC/서브넷, ALB, CloudFront, Route 53, SSM, Docker 이미지 및 호텔 DB 이름을 유지합니다. 별도 웹 EC2는 생성하지 않습니다. DR Bastion만 의도적으로 ASG 외부의 독립 EC2입니다.

## 이번 통합판: 공인 IP가 변경되어도 DR SG를 자동 갱신

**IP가 바뀌었을 때 `discover` 또는 `refresh-ip`만 실행하면 됩니다.** 이미 생성한 RDS, ASG, VPC 및 Bastion을 재생성하지 않습니다. 신규 구축 전에는 `setup`, `plan`, `apply`가 조회한 IP를 JSON에 저장합니다. `discover`, `preflight`, `configure-all`은 실제 SG까지 직접 동기화합니다. 이전 상태와 동일하면 AWS 변경 호출을 하지 않습니다.

```json
{
  "dr_ip_mode": "auto",
  "dr_source_cidr": "auto",
  "dr_trusted_cidrs": []
}
```

위는 기존 JSON에 합칠 **세 항목의 예시**이며 전체 파일을 덮어쓰면 안 됩니다. `dr_source_cidr`는 실행 후 마지막 IPv4/32로 저장되지만 `dr_ip_mode=auto`가 유지되어 다음 실행에서 다시 확인합니다. `manual`은 명시한 `dr_source_cidr`를 유지합니다. `refresh-ip --public-ip 실제_IP`는 한 번 수동 지정하며 auto 모드는 다음 조회 때 다시 자동으로 바뀝니다.

**자동 관리 범위:** 원래 Terraform state의 `aws_security_group.dr_bastion[0]`만 대상으로 현재 Bastion IP, VPC, SG 이름, 독점 ENI 연결을 검증합니다. TCP 22의 공인 IPv4 /32 규칙만 허용합니다. 원하는 목록 = 현재 IP + `dr_trusted_cidrs`. 새 규칙을 먼저 추가하고 조회한 다음 목록 밖의 기존 SSH /32를 제거합니다. 현재 SG에 콘솔로 추가한 다른 IP도 목록에 없으면 제거됩니다. 유지할 주소는 먼저 `dr_trusted_cidrs`에 넣으세요. 다른 포트, IPv6, 넓은 CIDR, 공유 SG가 보이면 자동 수정하지 않고 중단합니다. IP 조회 실패 시 기존 규칙/파일 유지. AWS API 일부 성공 후 실패 시 실제 SG 상태가 파일과 다를 수 있으며 `refresh-ip` 재실행으로 동기화합니다.

이전 실습의 SSH 접속 IP와 HTTPS 조회 IP가 달랐던 것처럼 VPN/NAT/프록시/다중 회선 때문에 HTTPS와 SSH의 외부 IP가 다를 수 있습니다. 두 IP가 실제 본인 네트워크임을 확인한 경우에만 `dr_trusted_cidrs`에 등록하세요. 주소를 하드코딩하거나 `0.0.0.0/0`로 열지 않습니다. 자동 조회는 프록시를 우회한 IPv4 HTTPS이며 실제 SSH 출발지와 항상 일치한다고 보장하지 않습니다. Bastion 로그 `sudo journalctl -u sshd -n 50 --no-pager`와 비교하세요.

### 이미 구축한 환경 업데이트 (삭제하지 않음)

1. 기존 `terraform.tfstate*`, `.terraform.lock.hcl`, 실제 `terraform.tfvars.json`, `credentials.json`, SSH 키, `/etc/hotel-dr`, `/backup/mariadb` 보존. 소스 백업은 권한 700 디렉터리에 보관합니다.
2. 기존 폴더에서 ZIP 덮어쓰기 → `chmod +x dr.py` → `./dr.py init` (provider 초기화) → 기존 JSON에 IP 옵션 추가. 이전 IP를 유지하려면 이때 trusted 목록에 등록합니다.
3. `./dr.py refresh-ip` → `./dr.py discover` → `./dr.py preflight`. 기존 복제 환경이 정상이고 Bastion도 그대로면 `./dr.py verify`만 실행합니다. Bastion만 교체했다면 `./dr.py reconnect`. 아직 DR 설치 전이라면 `./dr.py configure-all`.
4. `./dr.py plan`에서 SG 외 의도치 않은 교체가 없는지 확인. IP 갱신 자체에는 apply 불필요. 기존 state와 실제 환경을 공유해야 하며 다른 PC에서 빈 state로 기존 리소스에 apply하지 마세요.

### 자동 IP 감시 (선택, 실행 PC에서 명시적으로 켬)

```bash
./dr.py enable-ip-watch  # 현재 IP 동기화 + 사용자 systemd timer 등록 (2분)
systemctl --user list-timers --all | grep hotel-dr-ip
journalctl --user -u hotel-dr-ip.service -n 30 --no-pager
./dr.py disable-ip-watch # 프로젝트 이동/삭제 또는 AWS destroy 전에 중지
```

로그아웃 후에도 필요하면 관리자 승인으로 `sudo loginctl enable-linger $(whoami)`를 설정합니다. 실행 중인 Rocky PC, 사용자 systemd 세션, 기존 state 및 유효한 AWS CLI 프로필이 필요합니다. SSO 만료 시 다시 로그인해야 하며 PC 전원이 꺼지면 검사하지 않습니다. IAM 최소 추가 권한: `ec2:DescribeInstances`, `ec2:DescribeSecurityGroups`, `ec2:DescribeSecurityGroupRules`, `ec2:DescribeNetworkInterfaces`, `ec2:AuthorizeSecurityGroupIngress`, `ec2:RevokeSecurityGroupIngress`; 변경 권한은 가능하면 DR SG ARN으로 제한. 기본 AWS 설정 경로를 사용하고 쉘에만 있는 임시 환경 변수 키를 타이머에 복사하지 않습니다. 로컬 잠금으로 같은 프로젝트의 동시 dr.py 실행을 차단하지만 다른 PC 사이의 분산 잠금은 없습니다. **한 DR SG의 자동 갱신 PC는 한 대만 활성화**하고 다른 신뢰 PC의 IP는 trusted 목록에 넣으세요. 서로 다른 PC가 다른 설정 파일로 동시에 갱신하면 서로의 IP를 삭제할 수 있습니다. 일반 verify/백업은 AWS API에 의존하지 않도록 유지했습니다.

### SELinux 사전 해결 (Enforcing 유지)

```bash
sudo dnf upgrade --refresh -y selinux-policy selinux-policy-targeted
sudo restorecon -v /usr/bin/ssh
sudo systemd-run --wait --pipe --collect /usr/bin/ssh -V
```

여전히 203/EXEC이고 AVC가 `init_t` → `ssh_exec_t` execute 거부임을 확인한 경우에만 `./dr.py fix-selinux`를 실행합니다. 자동 비활성화하지 않습니다. 이 선택형 모듈은 init_t 전체의 SSH 실행 권한에 영향을 주므로 운영 환경의 보안 담당자 승인이 필요합니다. 추가 AVC가 발생하면 그 정책을 검토하세요. 원복은 터널 중지 후 `sudo semodule -r hotel_dr_ssh`입니다. 새 정책이 설치된 뒤 `preflight`를 다시 실행하세요. 실제 터널 시작 시 실패하면 Ansible이 journal을 출력합니다.

### 새 Bastion 인증 또는 ssh-keyscan 장애

`discover`는 새 인스턴스 ID를 감지하면 SSM에서 확인한 새 Fingerprint를 요청합니다. 과거 버전에서 ID가 기록되지 않았다면 `ansible/credentials.json`의 fingerprint만 비우고 SSM에서 재확인합니다. 이전 인증과 일치하는 캐시 키만 재사용하며 실제 SSH 로그인 성공 뒤에만 저장합니다. 공개 키 수집이 실패하는 경우 SSM에서 `sudo cat /etc/ssh/ssh_host_ed25519_key.pub`를 실행하여 **공개 호스트 키 한 줄**을 로컬 `bastion-host.pub`에 복사한 뒤 `./dr.py discover --host-key-file bastion-host.pub`로 실행할 수 있습니다. Fingerprint 검증과 StrictHostKeyChecking은 그대로 유지됩니다. 개인 호스트 키를 복사하지 마세요.

## 1. 환경 및 기본 설정

| 항목 | 설정 |
|---|---|
| 로컬 DR | Rocky Linux 10.x, 전용 VM, 일반 계정 + sudo |
| AWS 리전 | ap-northeast-2, AZ 2a/2c |
| 웹 EC2 | Amazon Linux 2023, t3.micro, Private subnet |
| 웹 ASG | 최소 1 / 희망 2 / 최대 2 (원본 기준), ALB health check |
| RDS | MariaDB 11.8.9 기본, db.t4g.micro, Single-AZ, gp2 20 GiB |
| Rocky DB | Rocky 기본 mariadb11.8 11.8.x 또는 기존 MariaDB Community 11.8.x |
| Docker | iamtaewon/hotel-web:v2 (원본), Flask/Python 3.11, 80:5000 |
| DB 이름 | hotel_db, users / rooms / reservations |
| DR 연결 | Rocky → SSH tunnel 127.0.0.1:13306 → Bastion → RDS:3306 (TLS 검증) |
| 백업 | 매시간 압축 논리 백업, 7일 보존, 매분 복제 감시 |

RDS와 Rocky는 11.8 **계열** 일치, 정확한 패치 버전은 저장소/서울 리전 가용성에 따라 다릅니다. AL2023의 mariadb105는 연결 및 SQL 실행용 **클라이언트**이며 별도의 DB 서버를 운영하지 않습니다. Docker Compose는 개발용 MariaDB 11.8, 호스트 DB 포트 127.0.0.1:3307(컨테이너 내부 3306), 웹 5000입니다. DR MariaDB와 충돌하지 않게 분리합니다. 원본 이미지가 Docker Hub에서 실제 pull 가능한지는 별도 확인 필요합니다. 수정된 docker/app.py는 직접 빌드/푸시하고 docker_image를 변경해야 배포됩니다.

## 2. 기존 소스 교체 시 (이미 AWS 인프라가 있다면)

**기존 Terraform state, 실제 설정, SSH 키, DB, 백업을 삭제하면 안 됩니다.** 신규 ZIP은 소스 전체만 포함하며 기존 프로젝트의 실행 데이터나 자격증명은 포함하지 않습니다. 현재 프로젝트 경로에서 계정/state 확인 후 같은 폴더에 소스만 덮어씁니다. 다른 디렉터리에서 빈 state로 apply하면 중복 생성/충돌 위험이 있습니다. 기존 파일은 먼저 백업합니다. 예시 경로: `/home/tf/hotel-dr`.

```bash
cd /home/tf/hotel-dr
./dr.py inventory
# ZIP을 이 디렉터리로 복사한 뒤 아래 실행
unzip -o teamcloud03-main-dr-autoip.zip
chmod +x dr.py
./dr.py doctor
./dr.py check-config
./dr.py init
./dr.py web-status
```

원본 팀 설정인 2대로 복구할 때(구버전의 1대 또는 0대 설정도 수정):

```bash
./dr.py recover-web --capacity 2
./dr.py web-status
./dr.py plan
```

이 명령은 기존 ASG의 min/desired/max만 1/2/2로 변경하고 Terraform JSON 설정에도 반영합니다. AWS ASG가 Launch Template으로 인스턴스를 생성합니다. `InService`, `Healthy`, ALB `healthy`가 모두 충족되면 성공합니다. ASG에 속하지 않은 ALB 대상은 표시만 하며 임의로 종료/등록 해제하지 않습니다. 별도 EC2가 DB에 접근 중이면 maintenance 전에 직접 확인하고 중지해야 합니다. ASG 자체가 누락되었거나 Launch Template/Target Group 연결이 손상됐다면 원래 state로 `./dr.py plan` → 검토 → `./dr.py apply` 후 다시 실행합니다.

새 Terraform 코드의 ELB health check, grace period 900초, 숫자 Launch Template 버전은 `plan` 검토 후 `apply`해야 반영됩니다. `recover-web`만으로는 기존 Launch Template 내용이 갱신되지 않습니다. 이미 정상인 EC2를 강제로 교체하지 않습니다. 새 LT 버전으로 기존 인스턴스 교체가 필요하면 AWS 콘솔 ASG → Instance refresh에서 별도 승인 후 실행합니다. RDS 또는 Bastion 교체 계획이 보이면 무조건 승인하지 말고 원인을 먼저 확인합니다.

## 3. 완전 신규 구축

기존 자원을 폐기하고 다시 구축할 경우 IP 타이머 사용 시 `disable-ip-watch`로 중지하고 먼저 기존 환경에서 `inventory`, 보존 데이터 백업, `reset-local`(로컬 데이터 삭제를 원할 때만), `destroy`를 수행합니다. state가 없는 기존 리소스를 자동 삭제하지 않습니다. 새 빈 폴더에 ZIP을 풀고 진행합니다. 신규 Rocky 10 전용 VM에는 Python 3, Ansible Core, sudo, curl, OpenSSH, unzip, Terraform, AWS CLI v2가 필요합니다. 예시:

```bash
sudo dnf install -y python3 ansible-core curl openssh-clients unzip
```

Terraform 및 AWS CLI v2가 없으면 OS/CPU에 맞는 공식 설치 안내를 이용합니다.
- https://developer.hashicorp.com/terraform/install
- https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html
- `aws configure` 또는 기존 IAM/SSO 자격증명 설정(실습 IAM 권한 필요: EC2/ASG/ELB/RDS/Route53/CloudFront/ACM/IAM/SSM, 관련 조회 및 변경).
- Route 53 public hosted zone, us-east-1 CloudFront용 ACM ARN 및 서울 ALB용 발급된 인증서 준비(원본 도메인 및 origin 도메인 포함).

```bash
mkdir -p ~/hotel-dr
cd ~/hotel-dr
# ZIP 복사 후
unzip teamcloud03-main-dr-autoip.zip
chmod +x dr.py
./dr.py init-files
vi terraform/terraform.tfvars.json
vi ansible/credentials.json
./dr.py setup
./dr.py doctor
./dr.py check-config
./dr.py init
./dr.py plan
./dr.py apply
./dr.py web-status
```

`init-files --prompt-passwords`를 사용하면 비어 있는 비밀번호만 숨김 입력합니다. 기존 설정값은 덮어쓰지 않습니다. `plan` 확인 후 `apply`는 새 plan을 작성하여 사용자 승인 후 동일 plan을 적용합니다. 설정 파일을 동시에 여러 터미널에서 변경하지 마세요.

### 실제 입력할 파일 (자동 생성)

`terraform/terraform.tfvars.json`
- `project_name`: Hotel(기존 이름 유지), `domain_name`: 실제 도메인, `acm_cert_arn_us_east_1`: 실제 ARN
- `db_username`: admin, `db_password`: 실제 AWS RDS 관리자 비밀번호, `db_name`: 생략 시 hotel_db
- `secret_key`: 신규 빈 문자열이면 자동 생성(32바이트 랜덤 hex); 기존 서비스는 기존 키 유지(최소 16자, 줄바꿈 없음).
- `docker_image`: iamtaewon/hotel-web:v2, `desired_capacity`: 2(원본), 1로 운영할 경우 명시 변경 가능
- `rds_engine_version`: 11.8.9, `enable_dr`: true, `dr_ip_mode`: auto(기본) 또는 manual, `dr_source_cidr`: 마지막으로 조회한 공인 IPv4/32(신규 auto), `dr_trusted_cidrs`: 별도로 유지할 신뢰 IPv4 /32 목록, `dr_public_key`: 신규 빈 문자열이면 setup이 생성

`ansible/credentials.json`
- `sudo_password`: Rocky 현재 일반 계정의 sudo 암호(한 줄), `replication_password`: MariaDB 복제 계정 hotel_dr_repl 암호(8~32 printable ASCII), `trusted_bastion_fingerprint`: 처음에는 빈 문자열 가능, `trusted_bastion_id`: 성공 시 자동 기록
- RDS 암호는 8~41 printable ASCII, AWS 제한 문자(`/`, 큰/작은따옴표, `@`, 공백) 제외. 복제/로컬 sudo 암호는 해당 각 프로그램의 제한을 따릅니다. JSON의 역슬래시와 큰따옴표는 이스케이프 필요. 기존 비밀번호를 자동 변경하지 않습니다.
- 실제 설정 권한 600, 소유자 현재 사용자. HCL tfvars와 JSON tfvars를 혼용하지 않습니다. 예시 HCL 파일은 원본 참고용입니다.

## 4. DR 설치 및 자동 복구

AWS 콘솔 서울 EC2 → DR Bastion → 연결 → Session Manager에서 실행:

```bash
sudo ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | awk '{print $2}'
```

위 SHA256 fingerprint를 `discover` 질문에 입력(또는 credentials에 입력). ssh-keyscan 출력만 신뢰하지 않습니다. 이후 Rocky에서:

```bash
./dr.py discover
./dr.py preflight
./dr.py configure-all
./dr.py web-status
./dr.py verify
```

`configure-all`은 IP/SG, SSH, RDS 포워딩, systemd SSH 실행 및 로컬 DB 사전 검사를 먼저 통과한 뒤 사용자 승인 후에만 일시 중지합니다. 현재 ASG의 희망 용량(1 또는 2)을 `.asg-before-pause.json`에 저장하고, ASG를 0대로 변경한 뒤 종료/ALB drain을 확인합니다. Rocky 10 MariaDB 설치 및 초기 복제 → 상태 검증 → 백업 복원 검증을 수행하고, 성공/실패 시 finally에서 ASG를 원래대로 복구합니다. 강제 종료/전원 차단/네트워크 장애로 자동 복구가 실패하면 아래 수동 명령으로 복구합니다. 실제 서비스가 중단되는 작업입니다. 다른 DB writer도 중지해야 합니다.

```bash
./dr.py recover-web
# 구버전에서 원래 2대를 복구하고 싶을 때 명시
./dr.py recover-web --capacity 2
```

개별 단계가 필요하면 `pause` → `configure` → `verify` → `smoke` → `resume` 순서로 실행합니다. configure/smoke는 ASG 0대 및 ALB 대상 종료 확인 필요. 실패해도 웹 서비스 복구는 `resume`으로 별도 실행하세요. `resume`/`recover-web`은 동일한 ASG 복구 명령입니다. 자동 백업/감시는 ASG 희망 용량을 건드리지 않습니다.

### 운영 중 확인

```bash
./dr.py web-status
./dr.py verify
sudo systemctl status hotel-dr-tunnel mariadb
sudo systemctl list-timers --all | grep hotel-dr
sudo journalctl -u hotel-dr-check.service -n 30 --no-pager
sudo journalctl -u hotel-dr-backup.service -n 30 --no-pager
sudo mariadb -e 'SHOW SLAVE STATUS\G'
```

ASG 실패 시 AWS ASG Activity, ALB Target Health, EC2 SSM의 `/var/log/hotel-bootstrap.log` 및 `docker ps`, `docker logs hotel-web` 확인. 비밀번호/환경 파일은 공유하지 않습니다. `doctor`에서 실제 OS, 도구, AWS 계정, 서울 RDS 엔진 버전을 검사합니다. Rocky 기본 mariadb11.8 패키지는 허용합니다. 기존 비관리 DB/백업, 혼합 또는 다른 버전 패키지는 자동 제거하지 않고 중단합니다. 별도 전용 VM 사용 권장. SELinux는 끄지 않으며, 13306 포트 라벨 충돌 또는 AVC 거부 시 `sudo ausearch -m AVC -ts recent`로 확인합니다. 기존 로컬 DR 원본이 변경되었으면 백업 보존 후 별도 재시드 필요.

## 5. 기타 운영 명령

| 명령 (`./dr.py` 뒤에 붙임) | 설명 |
|---|---|
| inventory | 계정, Terraform state, RDS 상태 |
| doctor / check-config | OS/도구/엔진/설정 및 sudo 검증 |
| backup | 즉시 로컬 압축 백업 |
| export | 복제 정지 후 장애 복구용 덤프 생성 (`/backup/mariadb/recovery/`) |
| refresh-ip | 공인 IPv4 재조회, 기존 DR SG 및 tfvars 직접 동기화 (전체 apply 불필요) |
| preflight | ASG 중단 전 IP, SSH 실행, DB 환경 및 RDS 포워딩 검사 |
| fix-selinux | 확인된 AVC에 대해 명시 승인 후 제한적 CIL 모듈 적용 |
| reconnect | 동일 RDS에서 Bastion만 바뀐 경우 터널 갱신, ASG 유지 |
| enable-ip-watch / disable-ip-watch | 선택형 2분 공인 IP 점검 user timer 시작/중지 |
| reset-local | 전용 Rocky 복제 DB 및 /backup/mariadb 삭제(승인 필수) |
| destroy | Terraform 관리 AWS 리소스 삭제(승인 필수) |

초기 복제 파일 `/backup/mariadb/initial`, 정기 백업 `/backup/mariadb/daily`(7일 보존), 장애 복구 export `/backup/mariadb/recovery`. `smoke`는 원본 binlog 위치까지 대기하고 세 테이블의 건수를 비교한 뒤 별도 임시 DB에 압축 해제한 백업을 복원하여 검증합니다(전체 checksum은 아님). RDS 장애 시 export를 별도 정상 RDS에 복원하고 앱 연결을 변경하는 작업은 수동입니다. 자동 RDS failover는 없습니다. 복제 지연으로 데이터 손실 가능성이 있습니다.

삭제 방지는 원래 요구에 맞게 Terraform에서 주석 처리. RDS final snapshot 미생성 및 자동 백업 삭제 설정입니다. 기존 수동 스냅샷, 외부 도메인/ACM, 로컬 백업, 별도 EC2는 AWS destroy로 삭제되지 않을 수 있습니다. 보존 데이터는 먼저 백업하세요. 부분 생성 상태에서 helper가 중단되면 `cd terraform; terraform state list; terraform plan -destroy`로 대상 확인 후 관리자가 직접 삭제해야 합니다.

## 6. 주요 변경 및 제한

- 원본 희망 용량 2 복원. pause 이전 실제 용량 저장, resume/recover-web에서 ASG 직접 갱신, ALB 상태 확인. 원본 ASG 및 Terraform 주소 유지. 새 인스턴스는 기존 LT에서 생성.
- ELB health check, 900초 grace period, 명시적 LT 버전, Docker pull 재시도, 초기 객실 중복 방지 로직 개선. 기존 독립 EC2는 자동 종료/편입하지 않음.
- Rocky 10 기본 MariaDB 11.8 패키지 및 기존 호환 Community 패키지 지원, 기존 배포판 DB 패키지 보호, RDS TLS CA 경로/권한, SELinux 포트 유형 설정, 압축 restore 스트림 오류 수정, 백업/검증 동시 작업 잠금.
- 비밀번호 및 Terraform state/user data에 민감 정보 포함 가능. 권한 600 및 전용 계정 사용. 실무에서는 Secrets Manager/Vault 권장. `no_log` 작업의 오류 상세는 민감할 수 있으므로 공개하지 말 것.
- ASG 2대, NAT, ALB, RDS, DR Bastion, EIP 등의 비용이 발생할 수 있으며 프리티어를 보장하지 않습니다. RDS Single-AZ, NAT 1개는 원본 구조를 유지한 것입니다.
- 실제 AWS 계정/로컬 Rocky VM에 접근하지 않았으므로 Terraform apply, MariaDB RPM 설치/복제, Docker pull 및 ALB 실제 정상 상태는 아직 검증되지 않았습니다. `TEST-RESULTS.md`에 수행한 검증 기록을 제공합니다.

공식 참고: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/MariaDB.Concepts.VersionMgmt.html / https://docs.aws.amazon.com/autoscaling/ec2/userguide/health-check-grace-period.html / https://mariadb.com/docs/server/server-management/install-and-upgrade-mariadb/installing-mariadb/binary-packages/rpm/yum
