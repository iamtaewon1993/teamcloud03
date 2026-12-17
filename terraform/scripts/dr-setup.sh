#!/bin/bash
set -euo pipefail
umask 077

STAGE_DIR="${1:?Stage directory required}"
LOG_FILE="/var/log/hotel-dr-setup.log"

on_error() {
    local rc=$?
    echo "[dr-setup] ERROR (exit $rc). Last 35 lines of $LOG_FILE:" >&2
    if [ -f "$LOG_FILE" ]; then
        tail -n 35 "$LOG_FILE" >&2 || true
    fi
    exit "$rc"
}
trap on_error ERR

cleanup() {
    rm -f "$STAGE_DIR/credentials.yml" "$STAGE_DIR/id_ed25519" "$STAGE_DIR/known_hosts" "$STAGE_DIR/ansible.zip" 2>/dev/null || true
    if [ -n "${ANSIBLE_ROOT:-}" ] && [ -d "$ANSIBLE_ROOT" ]; then
        rm -f "$ANSIBLE_ROOT/generated.json" 2>/dev/null || true
    fi
}
trap cleanup EXIT

# 1. Read Base64 JSON payload from stdin and strip any leading UTF-8 BOM / whitespace
PAYLOAD_B64="$(cat | tr -d '\r\n ' | sed 's/^\xef\xbb\xbf//')"
if [ -z "$PAYLOAD_B64" ]; then
    echo "Empty DR payload on stdin." >&2
    exit 1
fi

# 2. Extract ansible.zip normalizing Windows backslash separators ('\' -> '/') and CRLF -> LF
mkdir -p "$STAGE_DIR/ansible"
ANSIBLE_ROOT="$(python3 - "$STAGE_DIR" <<'PYEOF'
import sys, zipfile
from pathlib import Path

stage = Path(sys.argv[1])
extract_dir = stage / "ansible"
text_exts = {".yml", ".yaml", ".py", ".cfg", ".j2", ".service", ".timer", ".cil", ".json", ".sh", ".example"}

with zipfile.ZipFile(stage / "ansible.zip", "r") as zf:
    for info in zf.infolist():
        rel_name = info.filename.replace("\\", "/").lstrip("/")
        if not rel_name:
            continue
        parts = [p for p in rel_name.split("/") if p and p != "."]
        if any(p == ".." for p in parts):
            raise SystemExit(f"Unsafe zip entry: {info.filename}")
        dest = extract_dir.joinpath(*parts)
        if info.is_dir() or rel_name.endswith("/"):
            dest.mkdir(parents=True, exist_ok=True)
            continue
        dest.parent.mkdir(parents=True, exist_ok=True)
        data = zf.read(info)
        if dest.suffix.lower() in text_exts and b"\r" in data:
            data = data.replace(b"\r\n", b"\n").replace(b"\r", b"\n")
        dest.write_bytes(data)

site_files = list(extract_dir.rglob("site.yml"))
if not site_files:
    raise SystemExit("site.yml not found after extracting ansible.zip")
root = site_files[0].parent
for req in ("files/hotel_dr_ssh.cil", "files/dr-db.py", "templates/dr-ssh.service.j2"):
    if not (root / req).is_file():
        raise SystemExit(f"Required Ansible file missing after extraction: {root / req}")
print(root)
PYEOF
)"

# 3. Write secret files & generated.json (mode 0600) strictly via Python (never echoed to logs)
PAYLOAD_B64="$PAYLOAD_B64" ANSIBLE_ROOT="$ANSIBLE_ROOT" python3 - "$STAGE_DIR" <<'PYEOF'
import base64, json, os, sys
from pathlib import Path

stage = Path(sys.argv[1])
ansible_root = Path(os.environ["ANSIBLE_ROOT"])
raw_b64 = os.environ["PAYLOAD_B64"].lstrip("\ufeff").strip()
data = json.loads(base64.b64decode(raw_b64).decode("utf-8"))

def write_secret(path: Path, content: str):
    path.write_text(content, encoding="utf-8")
    path.chmod(0o600)

write_secret(stage / "id_ed25519", data["dr_ssh_private_key"])
write_secret(stage / "known_hosts", data["known_hosts"])
write_secret(ansible_root / "generated.json", json.dumps(data["generated"], indent=2) + "\n")

cred_yaml = (
    "vault_rds_admin_password: !unsafe " + json.dumps(data["rds_admin_password"], ensure_ascii=False) + "\n"
    "vault_repl_password: !unsafe " + json.dumps(data["repl_password"], ensure_ascii=False) + "\n"
)
write_secret(stage / "credentials.yml", cred_yaml)
PYEOF
unset PAYLOAD_B64

BASTION_IP="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["bastion_ip"])' "$ANSIBLE_ROOT/generated.json")"

# 4. Install Ansible Core and prerequisites on Rocky 10
echo "[dr-setup] Installing ansible-core and prerequisites..." | tee -a "$LOG_FILE"
dnf -y install ansible-core python3 curl openssh-clients policycoreutils-python-utils >>"$LOG_FILE" 2>&1

# 5. Rocky 10 SELinux check for systemd executing /usr/bin/ssh (Enforcing preserved)
echo "[dr-setup] Checking SELinux systemd SSH execution..." | tee -a "$LOG_FILE"
if ! systemd-run --wait --pipe --collect /usr/bin/ssh -V >>"$LOG_FILE" 2>&1; then
    restorecon -v /usr/bin/ssh >>"$LOG_FILE" 2>&1 || true
    if ! systemd-run --wait --pipe --collect /usr/bin/ssh -V >>"$LOG_FILE" 2>&1; then
        echo "[dr-setup] Applying hotel_dr_ssh.cil SELinux module (Enforcing preserved)..." | tee -a "$LOG_FILE"
        semodule -i "$ANSIBLE_ROOT/files/hotel_dr_ssh.cil" >>"$LOG_FILE" 2>&1
        systemd-run --wait --pipe --collect /usr/bin/ssh -V >>"$LOG_FILE" 2>&1
    fi
fi

# 6. Verify strict SSH connectivity to DR Bastion before running Ansible
echo "[dr-setup] Verifying strict SSH connectivity to DR Bastion ($BASTION_IP)..." | tee -a "$LOG_FILE"
ssh_ok=0
for attempt in $(seq 1 6); do
    if ssh -o BatchMode=yes \
           -o ConnectTimeout=10 \
           -o ConnectionAttempts=1 \
           -o StrictHostKeyChecking=yes \
           -o GlobalKnownHostsFile=/dev/null \
           -o UpdateHostKeys=no \
           -o HostKeyAlgorithms=ssh-ed25519 \
           -o GSSAPIAuthentication=no \
           -o UserKnownHostsFile="$STAGE_DIR/known_hosts" \
           -o IdentitiesOnly=yes \
           -i "$STAGE_DIR/id_ed25519" \
           "ec2-user@$BASTION_IP" true >>"$LOG_FILE" 2>&1; then
        ssh_ok=1
        break
    fi
    sleep 5
done
if [ "$ssh_ok" -ne 1 ]; then
    echo "Strict SSH login to DR Bastion ($BASTION_IP) failed. Check DR-SSH-SG public IP allowlist." >&2
    exit 1
fi

# 7. Execute teammate's Ansible playbook (site.yml)
echo "[dr-setup] Executing Ansible playbook site.yml..." | tee -a "$LOG_FILE"
cd "$ANSIBLE_ROOT"
ANSIBLE_NOCOLOR=1 ansible-playbook -i localhost, site.yml --extra-vars "@$STAGE_DIR/credentials.yml" >>"$LOG_FILE" 2>&1

echo "[dr-setup] Completed successfully." | tee -a "$LOG_FILE"
echo "DR_DB_SETUP_OK"
