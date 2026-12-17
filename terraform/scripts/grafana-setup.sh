#!/usr/bin/env bash
set -euo pipefail
umask 077
# Verify actual files, not just the exit status of the writer.
verify_files() {
    python3 - <<'PYVERIFY'
import json, pathlib, sys
paths = [
    ('/etc/grafana/provisioning/datasources/project-cloudwatch.yaml', 'datasource'),
    ('/etc/grafana/provisioning/dashboards/project.yaml', 'provider'),
    ('/etc/grafana/project-dashboards/project-monitoring.json', 'dashboard'),
]
for name, kind in paths:
    try:
        f = pathlib.Path(name)
        size = f.stat().st_size
        if size == 0:
            raise ValueError('empty')
        obj = json.loads(f.read_text(encoding='utf-8'))
        if kind == 'datasource':
            assert obj['datasources'][0]['uid'] == 'project-cloudwatch'
            assert obj['datasources'][0]['secureJsonData']['accessKey']
            assert obj['datasources'][0]['secureJsonData']['secretKey']
        elif kind == 'provider':
            assert obj['providers'][0]['options']['path'] == '/etc/grafana/project-dashboards'
        else:
            assert obj['metadata']['name'] == 'project-monitoring'
            assert obj['spec']['elements']
    except Exception as exc:
        print(f'Grafana file verification failed: {name} ({type(exc).__name__})', file=sys.stderr)
        sys.exit(1)
    print(f'OK {name}: {size} bytes')
PYVERIFY
    for f in /etc/grafana/provisioning/datasources/project-cloudwatch.yaml /etc/grafana/provisioning/dashboards/project.yaml /etc/grafana/project-dashboards/project-monitoring.json; do
        runuser -u grafana -- test -r "$f" || return 1
    done
}
if [[ ${1:-} == --verify-files ]]; then
    verify_files
    echo 'GRAFANA_FILES_OK'
    exit 0
fi
DASH=${1:?Dashboard path required}
LOG=/var/log/hotel-grafana-setup.log
install -m 0600 /dev/null "$LOG"
stage=initialization
log_stage() { printf '%s %s\n' "$(date -Is)" "$*" >> "$LOG"; }
log_stage 'setup started'
# Read credentials before package installation; never echo or enable xtrace.
PAYLOAD=$(mktemp /run/grafana-tf.XXXXXXXX)
trap 'rc=$?; rm -f "$PAYLOAD"; log_stage "exit=$rc stage=$stage"; exit "$rc"' EXIT
stage=payload
# Read the complete SSH stdin stream, including Windows line endings.
python3 -c 'import sys,base64,json; raw=sys.stdin.buffer.read(); raw=raw.decode("utf-8-sig"); data=base64.b64decode("".join(raw.split()),validate=True); json.loads(data); open(sys.argv[1],"wb").write(data)' "$PAYLOAD" || { echo 'Invalid Grafana payload received over SSH.' >&2; exit 1; }
stage=admin_config
# Configure initial admin password before Grafana starts.
install -d -m 0755 /etc/grafana /etc/systemd/system/grafana-server.service.d
python3 - "$PAYLOAD" <<'PYADMIN'
import json,sys,pathlib,os
p=json.load(open(sys.argv[1]))
# Only systemd reads this file; password stays out of CLI args.
f=pathlib.Path('/etc/grafana/project-admin.env'); val=p['admin_password'].replace('\\','\\\\').replace('"','\\"'); f.write_text('GF_SECURITY_ADMIN_PASSWORD="'+val+'"\n'); f.chmod(0o600); os.chown(f,0,0)
f=pathlib.Path('/etc/systemd/system/grafana-server.service.d/project.conf'); f.write_text('[Service]\nEnvironmentFile=/etc/grafana/project-admin.env\n'); f.chmod(0o644)
PYADMIN
test -s /etc/grafana/project-admin.env
test -s /etc/systemd/system/grafana-server.service.d/project.conf
log_stage 'admin configuration files nonempty'
systemctl daemon-reload
stage=package_install
# Rocky Linux / RHEL RPM installation (official Grafana repository).
cat > /etc/yum.repos.d/grafana.repo <<'REPO'
[grafana]
name=Grafana
baseurl=https://rpm.grafana.com
repo_gpgcheck=1
enabled=1
gpgcheck=1
gpgkey=https://rpm.grafana.com/gpg.key
sslverify=1
REPO
dnf install -y ca-certificates curl python3
dnf install -y grafana
version=$(rpm -q --qf '%{VERSION}' grafana)
major=${version%%.*}
[[ "$major" =~ ^[0-9]+$ ]] && (( major >= 13 )) || { echo 'Grafana 13+ required for supplied V2 dashboard'; exit 1; }
install -d -m 0750 -o root -g grafana /etc/grafana/project-dashboards
install -d -m 0755 /etc/systemd/system/grafana-server.service.d
stage=write_configuration
python3 - "$PAYLOAD" "$DASH" <<'PY'
import json,sys,pathlib,os,grp,tempfile
p=json.load(open(sys.argv[1])); d=json.load(open(sys.argv[2])); gid=grp.getgrnam('grafana').gr_gid
# JSON is valid YAML. Escape $ for Grafana provisioning variable interpolation.
def write(path,obj,mode=0o640):
    f=pathlib.Path(path)
    data=(json.dumps(obj,ensure_ascii=False,indent=2)+'\n').encode('utf-8')
    fd,tmp=tempfile.mkstemp(prefix='.'+f.name+'.',dir=f.parent)
    try:
        with os.fdopen(fd,'wb') as stream:
            if stream.write(data) != len(data):
                raise IOError('short write')
            stream.flush()
            os.fsync(stream.fileno())
            os.fchown(stream.fileno(),0,gid)
            os.fchmod(stream.fileno(),mode)
        if pathlib.Path(tmp).read_bytes() != data:
            raise IOError('temporary file readback mismatch')
        os.replace(tmp,f)
        if f.read_bytes() != data:
            raise IOError('final file readback mismatch')
    finally:
        if os.path.exists(tmp): os.unlink(tmp)
def escape(s): return s.replace('$','$$')
write('/etc/grafana/provisioning/datasources/project-cloudwatch.yaml',{'apiVersion':1,'datasources':[{'name':'CloudWatch','uid':'project-cloudwatch','type':'cloudwatch','access':'proxy','isDefault':True,'editable':False,'jsonData':{'authType':'keys','defaultRegion':p['region'],'customMetricsNamespaces':'CWAgent,'+p['namespace']},'secureJsonData':{'accessKey':escape(p['access_key']),'secretKey':escape(p['secret_key'])}}]})
write('/etc/grafana/provisioning/dashboards/project.yaml',{'apiVersion':1,'providers':[{'name':'project','orgId':1,'type':'file','allowUiUpdates':False,'updateIntervalSeconds':30,'options':{'path':'/etc/grafana/project-dashboards'}}]})
write('/etc/grafana/project-dashboards/project-monitoring.json',d)

PY
stage=verify_before_restart
if command -v restorecon >/dev/null; then
    restorecon -RF /etc/grafana/project-dashboards /etc/grafana/provisioning/dashboards /etc/grafana/provisioning/datasources
fi
verify_files >> "$LOG"
log_stage 'configuration verified before restart'
stage=restart_grafana
systemctl daemon-reload
systemctl enable grafana-server >/dev/null
systemctl restart grafana-server
if systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-port=3000/tcp
    firewall-cmd --add-port=3000/tcp
fi
stage=verify_api
# Verify login, datasource and dashboard existence using local API. Do not print credentials.
python3 - "$PAYLOAD" <<'PY'
import json,sys,time,urllib.request,base64
p=json.load(open(sys.argv[1])); auth=base64.b64encode(('admin:'+p['admin_password']).encode()).decode()
for i in range(60):
    try:
        for path in ('/api/datasources/uid/project-cloudwatch','/api/dashboards/uid/project-monitoring'):
            req=urllib.request.Request('http://127.0.0.1:3000'+path,headers={'Authorization':'Basic '+auth})
            with urllib.request.urlopen(req,timeout=5) as r:
                obj=json.load(r)
            if 'datasources/uid/' in path:
                if obj.get('uid') != 'project-cloudwatch': raise ValueError('unexpected datasource')
            else:
                uid=obj.get('dashboard',{}).get('uid') or obj.get('metadata',{}).get('name')
                if uid != 'project-monitoring': raise ValueError('unexpected dashboard')
        print('Grafana datasource and dashboard registered.'); break
    except Exception: time.sleep(3)
else: raise SystemExit('Grafana API verification failed; check service logs and template has no existing Grafana database.')
PY
stage=verify_after_restart
verify_files >> "$LOG"
log_stage 'API and configuration verified after restart'
echo 'GRAFANA_SETUP_OK'
stage=complete
