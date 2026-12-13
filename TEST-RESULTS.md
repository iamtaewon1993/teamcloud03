# 통합판 검증 기록

검증 범위: 제공된 최신 ASG ZIP의 전체 소스에 Rocky MariaDB 수정본 및 IP/SSH/사전 점검 통합. 실환경 변경은 하지 않았습니다.

- Python AST 문법 검사: 전체 Python 파일 통과. `dr.py` py_compile 및 CLI --help 통과.
- PyYAML: Ansible playbook 4개 및 Docker Compose 파싱 통과. JSON 예시 2개 파싱 통과.
- 오프라인 unittest 25개 통과: 기존 ASG 9개, IP 관리/사전 점검 11개, SSH 호스트 신뢰 5개.
- IP 모의 테스트: 현재 IPv4 변경, 신규 /32 추가 후 이전 /32 제거, trusted 목록 유지, 같은 IP면 AWS 변경 없음, 비공인/넓은 CIDR 거부, 조회/API 추가 실패 시 기존 규칙 유지, 공유 SG/예상 외 규칙 거부, manual 모드, preflight 실패 시 ASG pause 금지, 호스트 키 캐시 파싱.
- SSH 모의 테스트: 캐시 키 확인, 새 인스턴스 ID 재검증, fingerprint 불일치 거부, SSH 로그인 실패 시 이전 인증 파일 보존, SSM 공개 키 파일 사용.
- 실제 Terraform CLI/validate/plan/apply, AWS API, Ansible CLI 실행, Rocky RPM/SELinux 및 systemd timer 실제 동작, 실제 SSH/RDS/ALB/복제 검증은 실행하지 못했습니다. 해당 도구 및 계정/VM이 검증 환경에 없습니다. CIL 모듈은 opt-in이며 init_t 전체에 영향; 추가 AVC는 별도 확인이 필요합니다.
- HTTPS 조회 IP가 실제 SSH 출발지와 다를 수 있으며 다중 PC 분산 잠금은 구현하지 않았습니다. 동일 SG의 자동 갱신은 한 PC만 실행하고 추가 신뢰 IPv4를 설정하세요.

재실행: `python3 -m unittest discover -s tests -v` (AWS 불필요).
