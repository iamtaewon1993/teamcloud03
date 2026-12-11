#!/usr/bin/env bash
set -euo pipefail
umask 077
DASH=$1
# Read credentials before package installation; never echo or enable xtrace.
PAYLOAD=$(mktemp /run/grafana-tf.XXXXXXXX)
trap 'rm -f "$PAYLOAD"' EXIT
# Read the complete SSH stdin stream, including Windows line endings.
python3 -c 'import sys,base64,json; raw=sys.stdin.buffer.read(); raw=raw.decode("utf-8-sig"); data=base64.b64decode("".join(raw.split()),validate=True); json.loads(data); open(sys.argv[1],"wb").write(data)' "$PAYLOAD" || { echo 'Invalid Grafana payload received over SSH.' >&2; exit 1; }
# Configure initial admin password before Grafana starts.
install -d -m 0755 /etc/grafana /etc/systemd/system/grafana-server.service.d
python3 - "$PAYLOAD" <<'PYADMIN'
import json,sys,pathlib,os
p=json.load(open(sys.argv[1]))
# Only systemd reads this file; password stays out of CLI args.
f=pathlib.Path('/etc/grafana/project-admin.env'); val=p['admin_password'].replace('\\','\\\\').replace('"','\\"'); f.write_text('GF_SECURITY_ADMIN_PASSWORD="'+val+'"\n'); f.chmod(0o600); os.chown(f,0,0)
f=pathlib.Path('/etc/systemd/system/grafana-server.service.d/project.conf'); f.write_text('[Service]\nEnvironmentFile=/etc/grafana/project-admin.env\n'); f.chmod(0o644)
PYADMIN
systemctl daemon-reload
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
python3 - "$PAYLOAD" "$DASH" <<'PY'
import json,sys,pathlib,os,grp
p=json.load(open(sys.argv[1])); d=json.load(open(sys.argv[2])); gid=grp.getgrnam('grafana').gr_gid
# JSON is valid YAML. Escape $ for Grafana provisioning variable interpolation.
def write(path,obj,mode=0o640):
    f=pathlib.Path(path); f.write_text(json.dumps(obj,ensure_ascii=False,indent=2)+'\n'); os.chown(f,0,gid); f.chmod(mode)
def escape(s): return s.replace('$','$$')
write('/etc/grafana/provisioning/datasources/project-cloudwatch.yaml',{'apiVersion':1,'datasources':[{'name':'CloudWatch','uid':'project-cloudwatch','type':'cloudwatch','access':'proxy','isDefault':True,'editable':False,'jsonData':{'authType':'keys','defaultRegion':p['region'],'customMetricsNamespaces':'CWAgent,'+p['namespace']},'secureJsonData':{'accessKey':escape(p['access_key']),'secretKey':escape(p['secret_key'])}}]})
write('/etc/grafana/provisioning/dashboards/project.yaml',{'apiVersion':1,'providers':[{'name':'project','orgId':1,'type':'file','allowUiUpdates':False,'updateIntervalSeconds':30,'options':{'path':'/etc/grafana/project-dashboards'}}]})
write('/etc/grafana/project-dashboards/project-monitoring.json',d)

PY
systemctl daemon-reload
systemctl enable grafana-server >/dev/null
systemctl restart grafana-server
if systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-port=3000/tcp
    firewall-cmd --add-port=3000/tcp
fi
# Verify login, datasource and dashboard existence using local API. Do not print credentials.
python3 - "$PAYLOAD" <<'PY'
import json,sys,time,urllib.request,base64
p=json.load(open(sys.argv[1])); auth=base64.b64encode(('admin:'+p['admin_password']).encode()).decode()
for i in range(60):
    try:
        for path in ('/api/datasources/uid/project-cloudwatch','/api/dashboards/uid/project-monitoring'):
            req=urllib.request.Request('http://127.0.0.1:3000'+path,headers={'Authorization':'Basic '+auth})
            with urllib.request.urlopen(req,timeout=5) as r: json.load(r)
        print('Grafana datasource and dashboard registered.'); break
    except Exception: time.sleep(3)
else: raise SystemExit('Grafana API verification failed; check service logs and template has no existing Grafana database.')
PY
