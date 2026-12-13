#!/usr/bin/env python3
"""CLOUD HOTEL integrated lab runner. Execute as regular Rocky user with sudo."""
import argparse, fcntl, getpass, ipaddress, json, os, re, secrets, select, shutil, stat, subprocess, sys, tempfile, time
from pathlib import Path
ROOT=Path(__file__).resolve().parent; TF=ROOT/'terraform'; AN=ROOT/'ansible'; VAR=TF/'terraform.tfvars.json'; KEY=Path.home()/'.ssh/hotel-dr-ed25519'; KNOWN=Path.home()/'.ssh/hotel-dr-known_hosts'
CRED=AN/'credentials.json'; GENERATED=AN/'generated.json'; PAUSE=ROOT/'.asg-before-pause.json'
# [DR 추가] 비밀번호, Terraform plan 및 SSH 키를 기본적으로 소유자만 읽게 한다.
os.umask(0o077)
os.environ.setdefault('AWS_PAGER', '')
# [DR 추가] 프로젝트 경로를 고정하여 실행 위치와 관계없이 같은 state/설정을 사용한다.
def run(cmd,cwd=ROOT,capture=False,check=True,**kwargs):
    return subprocess.run(cmd,cwd=cwd,check=check,text=True,stdout=subprocess.PIPE if capture else None,**kwargs)
def tf(*args,capture=False):
    # [v3 개선] 누락된 Terraform 변수를 대화형으로 묻지 않고 즉시 오류 처리한다.
    if args[0] in ('init','plan','apply'): args=(args[0],'-input=false',*args[1:])
    return run(['terraform',*args],TF,capture)
def aws(*args,capture=False): return run(['aws','--region','ap-northeast-2','--cli-connect-timeout','10','--cli-read-timeout','20',*args],capture=capture)
def write(path,obj):
    # 원자적 교체: 작성 도중 실패하여 JSON이 손상되는 것을 방지한다.
    with tempfile.NamedTemporaryFile(mode='w',encoding='utf-8',dir=path.parent,delete=False) as out:
        temp=Path(out.name)
        try:
            out.write(json.dumps(obj,indent=2,ensure_ascii=False)+'\n'); out.flush()
            temp.chmod(0o600); os.replace(temp,path)
        finally: temp.unlink(missing_ok=True)

def init_files(prompt_passwords=False):
    # [v3 개선] 예시에서 실제 설정을 생성하되 기존 값은 절대로 덮어쓰지 않는다.
    if (TF/'terraform.tfvars').exists() or any(TF.glob('*.auto.tfvars*')):
        raise SystemExit('기존 HCL/auto.tfvars가 있습니다. 중복 설정을 정리한 후 실행하세요. 기존 파일은 변경하지 않았습니다.')
    for path in (VAR,CRED):
        if path.exists():
            print(f'유지: {path.relative_to(ROOT)}'); private_json(path); continue
        data=json.loads(Path(str(path)+'.example').read_text())
        # 배타적 생성으로 기존 파일 덮어쓰기 방지
        with path.open('x',encoding='utf-8') as out: json.dump(data,out,indent=2,ensure_ascii=False); out.write('\n')
        path.chmod(0o600); print(f'생성: {path.relative_to(ROOT)} (600)')
    if prompt_passwords:
        # 선택 기능: 신규/빈 비밀번호만 묻는다. 이미 입력된 값은 수정하지 않는다.
        for path,fields in ((VAR,[('db_password','RDS admin passwd (AWS RDS 관리자 암호): ')]),(CRED,[('sudo_password','Local user passwd (현재 Rocky Linux 계정의 sudo 암호): '),('replication_password','Replication user passwd (MariaDB 복제 계정 암호): ')])):
            data=private_json(path)
            for key,label in fields:
                value=data.get(key)
                if value and not str(value).startswith('REPLACE_'): continue
                value=getpass.getpass(label)
                if not value: raise SystemExit('빈 암호는 저장하지 않았습니다. 파일에서 직접 설정하세요.')
                data[key]=value
            write(path,data)
    print('설정 파일에서 실제 도메인, 인증서, 공인 IP 및 비밀번호를 확인하세요. 비밀번호는 출력하지 않습니다.')

def detect_public_ip():
    # Direct IPv4 HTTPS; do not silently use HTTP(S) proxy egress.
    try:
        raw=run(['curl','-4','--noproxy','*','--fail','--silent','--show-error','--connect-timeout','5','--max-time','12','https://checkip.amazonaws.com'],capture=True).stdout.strip()
        return str(public_cidr(raw).ip)
    except (OSError,ValueError,subprocess.CalledProcessError) as e:
        raise SystemExit('공인 IPv4 조회 실패. 기존 허용 규칙/설정을 유지합니다. VPN/프록시 또는 인터넷 확인; refresh-ip --public-ip 실제주소 사용 가능.') from e

def public_cidr(value):
    if not isinstance(value,str): raise ValueError('IPv4 address must be text')
    ip=ipaddress.IPv4Interface(value)
    if ip.network.prefixlen!=32 or not ip.ip.is_global or ip.ip.is_multicast or ip.ip.is_reserved:
        raise ValueError('Only public unicast IPv4 /32 is allowed: '+value)
    return ip

def desired_ip_config(v, override=None):
    # Auto mode remains enabled even after storing the last resolved /32.
    mode=v.get('dr_ip_mode','auto')
    if mode not in ('auto','manual'): raise SystemExit('dr_ip_mode must be auto or manual')
    source=override or (detect_public_ip() if mode=='auto' else v.get('dr_source_cidr',''))
    current=str(public_cidr(source))
    extras=v.get('dr_trusted_cidrs',[])
    if not isinstance(extras,list): raise SystemExit('dr_trusted_cidrs must be a JSON list')
    trusted=sorted({str(public_cidr(x)) for x in extras})
    if len(trusted)>10: raise SystemExit('At most 10 explicitly trusted IPv4 addresses')
    v.update(dr_ip_mode=mode,dr_source_cidr=current,dr_trusted_cidrs=trusted)
    return v, {current,*trusted}

def prepare_ip_config(override=None):
    v=cfg()
    if not v.get('enable_dr'): return v
    v,wanted=desired_ip_config(v,override)
    write(VAR,v)
    print('SSH IPv4 allowlist (Terraform):',', '.join(sorted(wanted)),flush=True)
    return v

def state_sg():
    # Do not guess by SG name; bind to this project's existing Terraform state.
    data=json.loads(tf('show','-json',capture=True).stdout)
    resources=data.get('values',{}).get('root_module',{}).get('resources',[])
    matches=[r['values']['id'] for r in resources if r.get('address')=='aws_security_group.dr_bastion[0]']
    if len(matches)!=1 or not re.fullmatch(r'sg-[0-9a-f]+',matches[0]):
        raise SystemExit('DR SG not found in original Terraform state. For first build use setup/init/plan/apply; never guess SG.')
    return matches[0]

def ssh_rules(sg):
    rules=aws_json('ec2','describe-security-group-rules','--filters','Name=group-id,Values='+sg)['SecurityGroupRules']
    result={}
    for r in rules:
        if r['IsEgress']: continue
        if r.get('GroupId')!=sg or r.get('IpProtocol')!='tcp' or r.get('FromPort')!=22 or r.get('ToPort')!=22 or not r.get('CidrIpv4'):
            raise SystemExit('Unexpected inbound rule on DR SG; no automatic edits. Inspect '+sg)
        cidr=str(public_cidr(r['CidrIpv4']))
        if cidr in result: raise SystemExit('Duplicate SSH rule; inspect '+sg)
        result[cidr]=r['SecurityGroupRuleId']
    return result

def sync_ip(o=None,override=None):
    # Explicit desired set on dedicated SG only: current IP + operator-maintained trusted IPs.
    v,wanted=desired_ip_config(cfg(),override)
    o=o or outputs()
    if not v.get('enable_dr') or not o.get('enabled'): raise SystemExit('DR disabled; no changes')
    sg=state_sg()
    instances=[i for r in aws_json('ec2','describe-instances','--instance-ids',o['bastion_id'])['Reservations'] for i in r['Instances']]
    if len(instances)!=1: raise SystemExit('Bastion identity not found; no changes')
    i=instances[0]
    if i.get('State',{}).get('Name')!='running' or i.get('PublicIpAddress')!=o['bastion_ip'] or {g['GroupId'] for g in i['SecurityGroups']}!={sg}:
        raise SystemExit('Bastion IP/state/SG differs from Terraform; inspect actual state, no changes')
    groups=aws_json('ec2','describe-security-groups','--group-ids',sg)['SecurityGroups']
    if len(groups)!=1 or groups[0]['GroupName']!=v['project_name']+'-DR-SSH-SG' or groups[0]['VpcId']!=i['VpcId']:
        raise SystemExit('DR SG name/VPC mismatch; no changes')
    enis=aws_json('ec2','describe-network-interfaces','--filters','Name=group-id,Values='+sg)['NetworkInterfaces']
    if not enis or any(e.get('Attachment',{}).get('InstanceId')!=o['bastion_id'] for e in enis):
        raise SystemExit('DR SG is shared or not attached exclusively to Bastion; no automatic edits')
    current=ssh_rules(sg)
    print('DR SG:',sg,'current:',sorted(current),'desired:',sorted(wanted),flush=True)
    # Add before removing old rules. If AWS rejects the addition, preserve old rules and config.
    for cidr in sorted(wanted-current.keys()):
        aws('ec2','authorize-security-group-ingress','--group-id',sg,'--protocol','tcp','--port','22','--cidr',cidr)
    for attempt in range(5):
        current=ssh_rules(sg)
        if wanted.issubset(current): break
        time.sleep(2)
    else: raise SystemExit('New rules not visible yet; old rules preserved. Retry refresh-ip.')
    for cidr in sorted(current.keys()-wanted):
        aws('ec2','revoke-security-group-ingress','--group-id',sg,'--security-group-rule-ids',current[cidr])
    for attempt in range(5):
        if set(ssh_rules(sg))==wanted: break
        time.sleep(2)
    else: raise SystemExit('SG rules changed concurrently or not converged; inspect and retry')
    if v!=cfg(): write(VAR,v)
    print('OK: DR SSH allowlist and tfvars synchronized:',', '.join(sorted(wanted)),flush=True)
    return v
def private_json(path):
    if not path.is_file(): raise SystemExit(f'Missing {path}. Copy the matching .example file and edit it.')
    st=path.stat()
    if st.st_uid!=os.getuid() or stat.S_IMODE(st.st_mode)&0o077:
        raise SystemExit(f'Protect {path}: owner must be current user, chmod 600 required.')
    try: value=json.loads(path.read_text())
    except (ValueError,UnicodeError): raise SystemExit(f'Invalid JSON in {path}; check quotes/commas/escaping (values hidden).')
    if not isinstance(value,dict): raise SystemExit(f'Expected a JSON object in {path}')
    return value
def cfg():
    if (TF/'terraform.tfvars').exists(): raise SystemExit('Use only terraform.tfvars.json with dr.py; do not keep duplicate terraform.tfvars.')
    if any(TF.glob('*.auto.tfvars')) or any(TF.glob('*.auto.tfvars.json')): raise SystemExit('Remove/relocate auto.tfvars overrides deliberately; helper uses terraform.tfvars.json only.')
    return private_json(VAR)
def outputs(): return json.loads(tf('output','-json','dr_config',capture=True).stdout)
def valid_rds(pwd):
    return isinstance(pwd,str) and 8<=len(pwd)<=41 and all(33<=ord(c)<=126 and c not in '/\"\'@' for c in pwd) and not pwd.startswith('REPLACE_')
def credentials(db=False):
    c=private_json(CRED)
    sudo=c.get('sudo_password')
    if not isinstance(sudo,str) or not sudo or any(x in sudo for x in ('\r','\n','\x00')) or sudo.startswith('REPLACE_'):
        raise SystemExit('Local user passwd: ansible/credentials.json의 sudo_password에 현재 Rocky 계정의 sudo 암호를 입력하세요. 한 줄, NUL 금지.')
    if db:
        pwd=cfg().get('db_password'); repl=c.get('replication_password')
        if not valid_rds(pwd): raise SystemExit('RDS admin passwd: terraform/terraform.tfvars.json의 db_password에 기존 AWS RDS 관리자 암호를 입력하세요 (8-41 ASCII, AWS 제한).')
        if not isinstance(repl,str) or not 8<=len(repl)<=32 or any(not 32<=ord(x)<=126 for x in repl) or repl.startswith('REPLACE_'):
            raise SystemExit('Replication user passwd: ansible/credentials.json의 replication_password에 MariaDB 복제 계정 암호를 입력하세요 (8-32 printable ASCII).')
    return c
# [DR 추가] sudo 암호는 stdin, Ansible 암호는 임시 600 변수 파일로 전달한다. argv에 암호를 넣지 않는다.
def sudo_run(args, *, check=True, fresh=False):
    c=credentials()
    opts=['sudo']+(['-k'] if fresh else [])+['-S','-p','','--']
    return run(opts+args,input=c['sudo_password']+'\n',check=check)
# [DR 추가] 자동 생성한 연결 정보와 실제 Terraform output의 일치 여부를 검증한다.
def validate_generated(o=None):
    if not GENERATED.is_file(): raise SystemExit('Missing ansible/generated.json. Run ./dr.py discover first.')
    g=private_json(GENERATED)
    if not g.get('enabled') or not all(g.get(k) for k in ('bastion_ip','bastion_id','rds_host','db_name','db_user','asg_name','rds_id','ssh_private_key','known_hosts_path','dedicated_host_confirm')):
        raise SystemExit('Incomplete/disabled DR connection data; run ./dr.py discover.')
    if o is not None and any(g.get(k)!=v for k,v in o.items()): raise SystemExit('Terraform output changed; run ./dr.py discover again.')
    for k in ('ssh_private_key','known_hosts_path'):
        if not Path(g[k]).is_file(): raise SystemExit('Missing SSH key/known_hosts; run discover after checking key.')
    return g
def ans(play, db=False):
    c=credentials(db)
    values={'ansible_become_password':c['sudo_password']}
    if db: values.update(vault_rds_admin_password=cfg()['db_password'],vault_repl_password=c['replication_password'])
    # Ansible !unsafe prevents literal password braces from becoming Jinja expressions.
    # No password is placed in command argv. Temp directory/file are private and removed on exit.
    with tempfile.TemporaryDirectory(prefix='hotel-dr-') as d:
        path=Path(d)/'credentials.yml'
        path.write_text(''.join(k+': !unsafe '+json.dumps(v,ensure_ascii=False)+'\n' for k,v in values.items()))
        path.chmod(0o600)
        run(['ansible-playbook','-i','localhost,',play,'--extra-vars','@'+str(path)],AN)
def confirm(description, action='yes'):
    # [v3 개선] 작업 설명을 먼저 표시하고 짧은 승인만 허용한다. 기본값은 취소.
    print('\n'+description,flush=True)
    label='yes/no' if action=='yes' else action+'/yes/no'
    try: answer=input(f'진행하시겠습니까? [{label}] (기본 no): ').strip().lower()
    except EOFError: answer='no'
    if answer not in ({'yes','y'} if action=='yes' else {action,'yes','y'}):
        raise SystemExit('취소: 승인되지 않았습니다.')

def apply_plan(*plan_args, description, action='apply', before_apply=None):
    # [v3 개선] 매번 최신 계획을 만들고 같은 계획만 승인/적용한다. 민감한 plan은 자동 정리한다.
    with tempfile.TemporaryDirectory(prefix='.hotel-plan-',dir=TF) as d:
        path=str(Path(d)/'hotel.tfplan')
        tf('plan',*plan_args,'-out='+path)
        confirm(description,action)
        if before_apply: before_apply()
        tf('apply',path)
# [DR 추가] 신규 환경 설정 검증, SSH 키/세션 키 생성. 기존 키 보존.
def setup():
    check_rocky(); v=cfg(); credentials(True)
    for tool in ('terraform','aws','ssh-keygen','ssh-keyscan','ansible-playbook'):
        if not shutil.which(tool): raise SystemExit('Install missing tool: '+tool)
    project=v.get('project_name','')
    if not re.fullmatch(r'[A-Za-z][A-Za-z0-9-]{0,23}',project): raise SystemExit('Invalid project prefix')
    domain=v.get('domain_name',''); cert=v.get('acm_cert_arn_us_east_1','')
    if not domain or domain.startswith('REPLACE_') or not cert.startswith('arn:aws:acm:us-east-1:') or 'REPLACE_' in cert: raise SystemExit('Set domain and ACM ARN in terraform.tfvars.json')
    if v.get('enable_dr') is not True: raise SystemExit('Set enable_dr to true for the DR lab.')
    v,_=desired_ip_config(v)
    if not v.get('docker_image'): raise SystemExit('Set docker_image.')
    aws('sts','get-caller-identity')
    KEY.parent.mkdir(mode=0o700,exist_ok=True)
    if not KEY.exists():
        if v.get('dr_public_key') or KEY.with_suffix('.pub').exists(): raise SystemExit('Existing public key without private key. Restore the original key; do not silently replace.')
        run(['ssh-keygen','-q','-t','ed25519','-N','','-f',str(KEY)])
    if not KEY.with_suffix('.pub').exists(): raise SystemExit('Missing matching public key')
    public=KEY.with_suffix('.pub').read_text().strip()
    if v.get('dr_public_key') and v['dr_public_key'].split()[:2]!=public.split()[:2]: raise SystemExit('Configured SSH key differs; preserve the existing key.')
    if not v.get('dr_public_key'): v['dr_public_key']=public
    if not v.get('secret_key'): v['secret_key']=secrets.token_hex(32)
    elif len(v['secret_key'])<16 or any(c in v['secret_key'] for c in ('\r','\n','\x00')) or v['secret_key'].startswith('REPLACE_'): raise SystemExit('Set secret_key to empty for NEW lab only, or keep existing valid key.')
    write(VAR,v)
    print('Configuration validated; SSH public key and session key retained/generated. No AWS resources created.')
def ssh_command(o, known=None):
    return ['ssh','-o','BatchMode=yes','-o','ConnectTimeout=10','-o','ConnectionAttempts=1','-o','StrictHostKeyChecking=yes','-o','GlobalKnownHostsFile=/dev/null','-o','UpdateHostKeys=no','-o','HostKeyAlgorithms=ssh-ed25519','-o','GSSAPIAuthentication=no','-o','UserKnownHostsFile='+str(known or KNOWN),'-o','IdentitiesOnly=yes','-i',str(KEY),'ec2-user@'+o['bastion_ip']]

def retry_call(fn,label,attempts=3):
    for n in range(attempts):
        try: return fn()
        except subprocess.CalledProcessError:
            if n+1==attempts: raise
            print(f'{label}: retry {n+2}/{attempts}; check actual SSH egress IP if repeated.',flush=True)
            time.sleep(5*(n+1))

def key_lines(text,ip):
    return sorted({' '.join([ip,*line.split()[1:3]]) for line in text.splitlines() if len(line.split())>=3 and line.split()[1]=='ssh-ed25519' and ip in line.split()[0].split(',')})
def fingerprint(line):
    parts=run(['ssh-keygen','-lf','-'],capture=True,input=line+'\n').stdout.split()
    return parts[1] if len(parts)>1 else ''

def discover(host_key_file=None):
    o=outputs()
    if not o['enabled']: raise SystemExit('Enable DR first')
    if not KEY.exists(): raise SystemExit('Missing private key '+str(KEY))
    sync_ip(o)
    ip=str(ipaddress.IPv4Address(o['bastion_ip']))
    print('Bastion:',ip,o['bastion_id'])
    print('Using SSM on the bastion, run: sudo ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub')
    c=private_json(CRED)
    expected=c.get('trusted_bastion_fingerprint','')
    if not isinstance(expected,str): raise SystemExit('trusted_bastion_fingerprint must be a string.')
    if c.get('trusted_bastion_id') and c['trusted_bastion_id']!=o['bastion_id']:
        print('New Bastion instance ID: independently verify the new fingerprint via SSM.'); expected=''
    expected=expected.strip() or input('Bastion SSH fingerprint (SSM에서 확인한 SHA256: 값, 비밀번호 아님): ').strip()
    if not re.fullmatch(r'SHA256:[A-Za-z0-9+/]{43}=?',expected): raise SystemExit('Expected SHA256 fingerprint')
    cached=key_lines(KNOWN.read_text(),ip) if KNOWN.is_file() else []
    if host_key_file:
        parts=Path(host_key_file).read_text().strip().split()
        if len(parts)<2 or parts[0]!='ssh-ed25519': raise SystemExit('Expected ED25519 public host key copied from SSM, never private key')
        lines=[ip+' '+parts[0]+' '+parts[1]]
    elif any(fingerprint(k)==expected for k in cached):
        lines=[k for k in cached if fingerprint(k)==expected]
        print('Using cached Bastion host key; verifying SSM fingerprint.')
    else:
        scan=retry_call(lambda:run(['ssh-keyscan','-T','15','-t','ed25519',ip],capture=True).stdout,'ssh-keyscan')
        lines=key_lines(scan,ip)
    if len(lines)!=1 or fingerprint(lines[0])!=expected:
        raise SystemExit('Fingerprint mismatch: do not connect. Verify via SSM; use --host-key-file or clear old fingerprint only for verified replacement.')
    # Stage host key; commit only after strict SSH login succeeds.
    KNOWN.parent.mkdir(mode=0o700,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=KNOWN.parent,prefix='.hotel-host-') as d:
        candidate=Path(d)/'known_hosts'; candidate.write_text(lines[0]+'\n'); candidate.chmod(0o600)
        login=retry_call(lambda:run(ssh_command(o,candidate)+["printf '%s\\n' \"$SSH_CONNECTION\""],capture=True),'SSH login')
        observed=login.stdout.strip().split()
        if len(observed)==4:
            print('Actual SSH source observed by Bastion:',observed[0],flush=True)
            try: actual=str(public_cidr(observed[0]))
            except ValueError: actual=None
            v=cfg(); allowed={v['dr_source_cidr'],*v.get('dr_trusted_cidrs',[])}
            if actual and actual not in allowed: print('WARNING: SSH egress differs from configured HTTPS allowlist; inspect routing and explicitly trusted IPs.',flush=True)
        os.replace(candidate,KNOWN)
    o.update(ssh_private_key=str(KEY),known_hosts_path=str(KNOWN),dedicated_host_confirm='DEDICATED-HOTEL-DR')
    write(GENERATED,o)
    c.update(trusted_bastion_fingerprint=expected,trusted_bastion_id=o['bastion_id']); write(CRED,c)
    print('OK: ansible/generated.json created (verified SSH); fingerprint saved.')

# [v4] ASG만 변경. RDS, NAT, Bastion 및 다른 Terraform 리소스에 대한 apply를 하지 않는다.
def aws_json(*args):
    return json.loads(aws(*args,'--output','json',capture=True).stdout)
def group(o):
    groups=aws_json('autoscaling','describe-auto-scaling-groups','--auto-scaling-group-names',o['asg_name'])['AutoScalingGroups']
    if len(groups)!=1: raise SystemExit('ASG missing: run ./dr.py plan and apply with the ORIGINAL Terraform state; never create standalone web EC2.')
    return groups[0]
def web_snapshot(o,g):
    targets={}
    for arn in g.get('TargetGroupARNs',[]):
        targets[arn]={x['Target']['Id']:x['TargetHealth']['State'] for x in aws_json('elbv2','describe-target-health','--target-group-arn',arn)['TargetHealthDescriptions']}
    return targets
def ready(g,targets,n):
    instances=g.get('Instances',[])
    return (g['MinSize']==1 and g['MaxSize']==2 and g['DesiredCapacity']==n and len(instances)==n and bool(targets)
            and all(i['LifecycleState']=='InService' and i['HealthStatus']=='Healthy' and all(t.get(i['InstanceId'])=='healthy' for t in targets.values()) for i in instances))
def web_status(wait=False,n=None):
    o=outputs(); deadline=time.monotonic()+1200
    while True:
        g=group(o); targets=web_snapshot(o,g); n=g['DesiredCapacity'] if n is None else n
        print('ASG:',g['AutoScalingGroupName'],'min/desired/max:',g['MinSize'],g['DesiredCapacity'],g['MaxSize'],'launch template:',g.get('LaunchTemplate'),flush=True)
        print('Web ASG members:',[(i['InstanceId'],i['LifecycleState'],i['HealthStatus']) for i in g['Instances']], 'ALB:',targets,flush=True)
        print('DR Bastion (standalone by design):',o.get('bastion_id'),flush=True)
        extra=set().union(*(set(t) for t in targets.values()))-{i['InstanceId'] for i in g['Instances']}
        if extra: print('Non-ASG ALB targets (inspect before removing):',sorted(extra),flush=True)
        if ready(g,targets,n): print('OK: all expected web EC2 belong to ASG and are ALB healthy.'); return
        if not wait: return
        if time.monotonic()>=deadline:
            aws('autoscaling','describe-scaling-activities','--auto-scaling-group-name',o['asg_name'],'--max-items','5')
            raise SystemExit('ASG/ALB did not become healthy within 20 minutes. Inspect scaling activities and /var/log/hotel-bootstrap.log via SSM; no standalone EC2 created.')
        time.sleep(15)
def pause_identity(o,g):
    return {'asg_name':o['asg_name'],'asg_arn':g['AutoScalingGroupARN'],'rds_id':o['rds_id'],'rds_host':o['rds_host']}
def saved_pause(o,g):
    if not PAUSE.exists(): return None
    saved=private_json(PAUSE)
    if any(saved.get(k)!=v for k,v in pause_identity(o,g).items()): raise SystemExit('Saved pause belongs to a different ASG/RDS; inspect .asg-before-pause.json before removing it.')
    if saved.get('desired_capacity') not in (1,2): raise SystemExit('Invalid saved ASG capacity')
    return saved
def configured_capacity():
    n=cfg().get('desired_capacity',2)
    return n if n in (1,2) else 2 # legacy v3 paused config; original team default 2

def change_asg(o,n):
    g=group(o)
    if not g.get('LaunchTemplate') or not g.get('TargetGroupARNs'): raise SystemExit('ASG missing launch template or ALB target group; repair via Terraform plan/apply first.')
    blocked={x['ProcessName'] for x in g.get('SuspendedProcesses',[])} & {'Launch','Terminate','AddToLoadBalancer','HealthCheck','ReplaceUnhealthy'}
    if blocked: raise SystemExit('ASG processes suspended: '+', '.join(sorted(blocked))+'; review/resume via AWS console before retrying.')
    # Write intended Terraform config too, avoiding drift on next apply. Keep intent if API fails.
    v=cfg(); v['desired_capacity']=n; write(VAR,v)
    aws('autoscaling','update-auto-scaling-group','--auto-scaling-group-name',o['asg_name'],'--min-size',str(0 if n==0 else 1),'--max-size','2','--desired-capacity',str(n))
def pause_web(approve=True):
    o=outputs(); g=group(o); saved=saved_pause(o,g)
    if g['DesiredCapacity'] not in (0,1,2) or g['MaxSize']!=2 or g['MinSize'] not in (0,1): raise SystemExit('Unexpected ASG sizing; review manually.')
    if g['DesiredCapacity']!=0 and g['MinSize']!=1: raise SystemExit('Unexpected active ASG minimum size; review manually.')
    # Refuse a separate live web target: ASG pause would not stop its database writes.
    ids={i['InstanceId'] for i in g['Instances']}
    extra={i for t in web_snapshot(o,g).values() for i,state in t.items() if i not in ids and state not in ('unused',)}
    if extra: raise SystemExit('Non-ASG ALB targets remain: '+', '.join(sorted(extra))+'; review/stop these writers before maintenance.')
    if approve: confirm('웹 ASG만 0대로 줄입니다. 웹 서비스 중단 및 EC2 종료가 발생합니다. 기존 RDS는 유지합니다.')
    if not saved:
        n=g['DesiredCapacity'] or configured_capacity()
        write(PAUSE,dict(pause_identity(o,g),desired_capacity=n))
    change_asg(o,0); ensure_paused(wait=True)
def resume_web(n=None,approve=True):
    o=outputs(); g=group(o); saved=saved_pause(o,g)
    n=n if n is not None else (saved['desired_capacity'] if saved else configured_capacity())
    if approve: confirm(f'기존 ASG를 최소 1 / 희망 {n} / 최대 2대로 복구합니다. Launch Template이 웹 EC2를 생성하며 ALB 정상 상태까지 확인합니다.')
    change_asg(o,n); web_status(wait=True,n=n)
    PAUSE.unlink(missing_ok=True)
def paused(o):
    g=group(o)
    return g['DesiredCapacity']==0 and not g['Instances']
def ensure_paused(wait=False):
    o=outputs(); deadline=time.monotonic()+600
    def fully_paused():
        return paused(o) and not any(state!='unused' for t in web_snapshot(o,group(o)).values() for state in t.values())
    while not fully_paused():
        if not wait or time.monotonic()>=deadline: raise SystemExit('Pause ASG and wait until all instances terminate before seed/smoke. Stop any other writers too.')
        print('Waiting for ASG instances to terminate...',flush=True); time.sleep(10)
    print('ASG has no instances and no active ALB targets. Stop any other DB writers too.')
    return o

def ssh_systemd_probe():
    sudo_run(['systemd-run','--wait','--pipe','--collect','/usr/bin/ssh','-V'])

def fix_selinux():
    check_rocky(); credentials()
    try: ssh_systemd_probe()
    except subprocess.CalledProcessError: pass
    else: print('systemd SSH already works; no policy installed.'); return
    sudo_run(['ausearch','-m','AVC,USER_AVC','-ts','recent','-i'],check=False)
    confirm('Only proceed if AVC confirms init_t -> ssh_exec_t execute denial. This opt-in module allows SSH execution for ALL init_t services, not only hotel-dr. SELinux remains enforcing. For production prefer dedicated domain/vendor fix.')
    sudo_run(['semodule','-i',str(AN/'files/hotel_dr_ssh.cil')]); ssh_systemd_probe()

def preflight(o=None):
    check_rocky(); credentials(True); o=o or outputs(); sync_ip(o)
    validate_generated(o)
    sudo_run(['true'],fresh=True)
    managed=sudo_run(['test','-f','/etc/hotel-dr/config.json'],check=False).returncode==0
    if not managed and any(sudo_run(['test','-e',path],check=False).returncode==0 for path in ('/var/lib/mysql/mysql','/backup/mariadb')):
        raise SystemExit('Unmanaged local DB/backup exists. Review and preserve it before initial DR. No ASG pause or data deletion.')
    packages={pkg:run(['rpm','-q','--qf','%{VERSION}',pkg],capture=True,check=False) for pkg in ('MariaDB-server','mariadb11.8-server','mariadb-server')}
    existing=[pkg for pkg,result in packages.items() if result.returncode==0]
    if 'mariadb-server' in existing or len(existing)>1 or any(not packages[pkg].stdout.startswith('11.8.') for pkg in existing):
        raise SystemExit('Incompatible or mixed MariaDB packages. Review before ASG pause; no uninstall/downgrade performed.')
    try: ssh_systemd_probe()
    except subprocess.CalledProcessError:
        sudo_run(['ausearch','-m','AVC,USER_AVC','-ts','recent','-i'],check=False)
        raise SystemExit('systemd SSH execution failed BEFORE ASG pause. Update SELinux policy; if confirmed AVC use ./dr.py fix-selinux (explicit approval).')
    host=o['rds_host']
    if not re.fullmatch(r'[A-Za-z0-9.-]+',host): raise SystemExit('Invalid RDS hostname')
    # SSH -W requests the same direct-tcpip forwarding as the persistent tunnel.
    # Check a MariaDB greeting without credentials or modifications to DB data.
    cmd=ssh_command(o); cmd[-1:-1]=['-W',host+':3306']
    with subprocess.Popen(cmd,cwd=ROOT,stdin=subprocess.PIPE,stdout=subprocess.PIPE) as proc:
        try:
            deadline=time.monotonic()+20; greeting=b''
            while len(greeting)<5:
                remaining=deadline-time.monotonic()
                if remaining<=0 or not select.select([proc.stdout],[],[],remaining)[0]: break
                chunk=os.read(proc.stdout.fileno(),5-len(greeting))
                if not chunk: break
                greeting+=chunk
            if len(greeting)<5 or greeting[3]!=0 or greeting[4]!=10:
                raise SystemExit('SSH direct-tcpip RDS handshake failed BEFORE ASG pause. Inspect SG, PermitOpen, RDS status and SSH output.')
        finally:
            if proc.poll() is None:
                proc.terminate()
                try: proc.wait(timeout=3)
                except subprocess.TimeoutExpired: proc.kill(); proc.wait()
    print('OK: IP/SG, strict SSH, systemd SSH execution and RDS handshake via SSH forwarding checked; DB login/TLS not tested.')

def configure_dr():
    credentials(True); check_rocky(); validate_generated(ensure_paused())
    try: ans('site.yml',True)
    except subprocess.CalledProcessError:
        sudo_run(['journalctl','-u','hotel-dr-tunnel','-n','40','--no-pager'],check=False)
        sudo_run(['ausearch','-m','AVC,USER_AVC','-ts','recent','-i'],check=False)
        raise

def smoke_dr():
    credentials(True); validate_generated(ensure_paused()); ans('smoke-test.yml',True)
def configure_all():
    # Do not stop any web EC2 until the network and systemd check pass.
    preflight()
    confirm('DR 초기 설정을 위해 웹을 일시 중단합니다. 다른 DB writer도 중지했는지 확인하세요. 성공/실패 후 기존 ASG 용량을 복구합니다.')
    try:
        pause_web(approve=False); configure_dr(); ans('verify.yml'); smoke_dr()
    finally:
        if PAUSE.exists():
            print('Restoring original ASG capacity...',flush=True)
            resume_web(approve=False)

def verify_dr():
    if sudo_run(['test','-x','/usr/local/sbin/hotel-dr-db'],check=False).returncode:
        sudo_run(['journalctl','-u','hotel-dr-tunnel','-n','30','--no-pager'],check=False)
        raise SystemExit('DR command missing: initial Ansible install did not finish. Run preflight, inspect tunnel, then configure-all. Do not copy helper alone.')
    ans('verify.yml')

def ip_watch(enable):
    # Run under the existing non-root AWS CLI identity. Never export secrets to unit files.
    if not enable:
        run(['systemctl','--user','disable','--now','hotel-dr-ip.timer']); return
    if any(os.environ.get(k) for k in ('AWS_ACCESS_KEY_ID','AWS_SECRET_ACCESS_KEY','AWS_SESSION_TOKEN','AWS_WEB_IDENTITY_TOKEN_FILE','AWS_CONTAINER_CREDENTIALS_RELATIVE_URI','AWS_CONTAINER_CREDENTIALS_FULL_URI')):
        raise SystemExit('Use a persistent AWS CLI profile/credential provider, not shell-only credential environment variables, for the timer.')
    if any(os.environ.get(k) for k in ('AWS_CONFIG_FILE','AWS_SHARED_CREDENTIALS_FILE')):
        raise SystemExit('Timer expects standard ~/.aws config/credentials paths.')
    if cfg().get('dr_ip_mode','auto')!='auto': raise SystemExit('IP watcher requires auto mode')
    confirm('Enable 2-minute user timer. Only one Rocky host may manage the current IP for this shared DR SG; other trusted PCs must use dr_trusted_cidrs. AWS CLI profile must remain valid.')
    sync_ip()
    unitdir=Path.home()/'.config/systemd/user'; unitdir.mkdir(parents=True,exist_ok=True)
    def quote(x):
        if any(c in str(x) for c in ('\n','\r','\x00')): raise ValueError('Invalid systemd path')
        return '"'+str(x).replace('\\','\\\\').replace('"','\\"').replace('%','%%').replace('$','$$')+'"'
    profile=os.environ.get('AWS_PROFILE') or os.environ.get('AWS_DEFAULT_PROFILE') or 'default'
    path=os.environ.get('PATH','/usr/local/bin:/usr/bin:/bin')
    service='[Unit]\nDescription=Hotel DR IPv4 synchronization\n[Service]\nType=oneshot\nEnvironment='+quote('AWS_PROFILE='+profile)+'\nEnvironment='+quote('PATH='+path)+'\nExecStart='+quote(sys.executable)+' '+quote(ROOT/'dr.py')+' refresh-ip\nTimeoutStartSec=180\n'
    (unitdir/'hotel-dr-ip.service').write_text(service)
    (unitdir/'hotel-dr-ip.timer').write_text('[Unit]\nDescription=Check DR public IPv4 every two minutes\n[Timer]\nOnStartupSec=30s\nOnUnitActiveSec=2min\nAccuracySec=10s\n[Install]\nWantedBy=timers.target\n')
    run(['systemctl','--user','daemon-reload']); run(['systemctl','--user','enable','--now','hotel-dr-ip.timer'])
    print('Timer enabled. Optional: sudo loginctl enable-linger '+getpass.getuser()+' (runs after logout; explicit administrator choice). Disable before destroy/moving project.')

def check_rocky():
    info={k:v.strip('"') for line in Path('/etc/os-release').read_text().splitlines() if '=' in line for k,v in [line.split('=',1)]}
    if info.get('ID')!='rocky' or info.get('VERSION_ID','').split('.')[0]!='10': raise SystemExit('This DR release targets dedicated Rocky Linux 10.x. Actual: '+info.get('PRETTY_NAME','unknown'))
    print('Local OS:',info.get('PRETTY_NAME'))
def doctor():
    check_rocky()
    for tool in ('python3','terraform','aws','ansible-playbook','ssh','ssh-keygen','ssh-keyscan','sudo','dnf','curl'):
        if not shutil.which(tool): raise SystemExit('Missing prerequisite: '+tool)
    for cmd in (['python3','--version'],['terraform','version'],['aws','--version'],['ansible-playbook','--version']): run(cmd)
    v=cfg(); credentials(True); aws('sts','get-caller-identity')
    versions=aws_json('rds','describe-db-engine-versions','--engine','mariadb','--engine-version',v.get('rds_engine_version','11.8.9'))['DBEngineVersions']
    if not versions or not versions[0]['EngineVersion'].startswith('11.8.'): raise SystemExit('RDS 11.8 version not available in Seoul; check AWS supported versions and set an available 11.8.x.')
    print('RDS engine available:',versions[0]['EngineVersion'])
    installed=[run(['rpm','-q',pkg],capture=True,check=False) for pkg in ('MariaDB-server','mariadb-server','mariadb11.8-server')]
    print('MariaDB server packages:',', '.join(x.stdout.strip() for x in installed if x.returncode==0) or 'not yet installed')
    print('OK: prerequisites/config checked. Run check-config for sudo.')
def inventory():
    aws('sts','get-caller-identity'); tf('state','list');
    try:
        o=outputs(); aws('rds','describe-db-instances','--db-instance-identifier',o['rds_id'],'--query','DBInstances[].{ID:DBInstanceIdentifier,Protection:DeletionProtection,Status:DBInstanceStatus,Backup:BackupRetentionPeriod}')
    except subprocess.CalledProcessError: print('RDS/output unavailable; inspect AWS console and exact state.')
# [DR 추가] 삭제 방지 상태 확인 및 삭제 계획 승인. AWS 외부 백업은 관리자가 정리.
def destroy():
    o=outputs()
    if not o['rds_id']: raise SystemExit('No RDS state output')
    print('Stop/reset local DR separately before AWS deletion; local backups are not deleted by Terraform.')
    result=aws('rds','describe-db-instances','--db-instance-identifier',o['rds_id'],'--query','DBInstances[0].DeletionProtection','--output','text',capture=True).stdout.strip()
    if result.lower()=='true':
        confirm('RDS 삭제 방지를 해제합니다. 이 작업만으로 DB가 삭제되지는 않지만 이후 삭제가 가능해집니다.'); aws('rds','modify-db-instance','--db-instance-identifier',o['rds_id'],'--no-deletion-protection','--apply-immediately'); aws('rds','wait','db-instance-available','--db-instance-identifier',o['rds_id'])
        if aws('rds','describe-db-instances','--db-instance-identifier',o['rds_id'],'--query','DBInstances[0].DeletionProtection','--output','text',capture=True).stdout.strip().lower()!='false': raise SystemExit('Protection still enabled; retry after checking RDS')
    apply_plan('-destroy',description='위 Terraform 계획에 있는 AWS 리소스를 삭제합니다. RDS 데이터 및 자동 백업이 제거되며 최종 스냅샷을 생성하지 않습니다. 기존 별도 스냅샷/외부 리소스는 남을 수 있습니다.',action='delete'); tf('state','list')
# [DR 추가] 전용 서버의 복제 DB/백업 삭제, 서비스 중지. 패키지/설정은 유지.
def reset_local():
    sudo_run(['test','-f','/etc/hotel-dr/config.json'])
    confirm('Rocky의 관리 대상 복제 DB와 /backup/mariadb 전체(복구 export 포함)를 영구 삭제합니다. AWS DB는 삭제하지 않습니다.',action='delete')
    for unit in ('hotel-dr-check.timer','hotel-dr-backup.timer','hotel-dr-tunnel.service','hotel-dr-check.service','hotel-dr-backup.service'):
        sudo_run(['systemctl','stop',unit],check=False)
        sudo_run(['systemctl','disable',unit],check=False)
    sudo_run(['env','HOTEL_RESET=DELETE-HOTEL-DR','/usr/local/sbin/hotel-dr-db','reset'])
    # retain ownership marker and DB packages so a rerun can seed the same dedicated host
    print('Local replica DB and backup files deleted. MariaDB packages/config, SSH key and local credentials retained; remove manually only if no longer needed.')
def main():
    p=argparse.ArgumentParser(); p.add_argument('action',choices=['init-files','setup','check-config','init','plan','apply','discover','pause','resume','configure','verify','smoke','backup','export','refresh-ip','inventory','destroy','reset-local','doctor','configure-all','recover-web','web-status','preflight','fix-selinux','enable-ip-watch','disable-ip-watch','reconnect']); p.add_argument('--capacity',type=int,choices=[1,2],default=None); p.add_argument('--prompt-passwords',action='store_true',help='init-files에서 빈 암호만 설명과 함께 입력 (선택)'); p.add_argument('--public-ip',help='refresh-ip에서 수동 공인 IPv4 지정 (선택)'); p.add_argument('--host-key-file',help='discover: SSM에서 별도 확인한 ED25519 공개 호스트 키 파일'); a=p.parse_args()
    if a.host_key_file and a.action!='discover': p.error('--host-key-file only for discover')
    lock=(ROOT/'.dr.lock').open('a')
    try: fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
    except BlockingIOError:
        if a.action=='refresh-ip': print('Another local DR command is running; skip IP refresh.'); return
        raise SystemExit('Another local DR command is running; retry after it exits.')
    if a.capacity is not None and a.action not in ('resume','recover-web'): p.error('--capacity is only for resume/recover-web')
    if a.prompt_passwords and a.action!='init-files': p.error('--prompt-passwords is only for init-files')
    if a.public_ip and a.action!='refresh-ip': p.error('--public-ip is only for refresh-ip')
    if a.action=='init-files': init_files(a.prompt_passwords)
    elif a.action=='setup': setup()
    elif a.action=='check-config':
        credentials(True); sudo_run(['whoami'],fresh=True); print('OK: credential files and sudo checked (RDS login not tested).')
    elif a.action=='init': tf('init'); tf('validate')
    elif a.action=='plan': prepare_ip_config(); tf('plan')
    elif a.action=='apply': prepare_ip_config(); apply_plan(description='위 Terraform 계획대로 AWS 리소스를 생성/변경합니다. 교체, 삭제 및 비용을 확인하세요.')
    elif a.action=='discover': discover(a.host_key_file)
    elif a.action=='preflight': preflight()
    elif a.action=='reconnect':
        preflight(); confirm('기존 DR의 Bastion 연결 정보만 갱신합니다. DB 복제본/백업/ASG는 유지합니다.'); ans('reconnect.yml')
    elif a.action=='fix-selinux': fix_selinux()
    elif a.action=='enable-ip-watch': ip_watch(True)
    elif a.action=='disable-ip-watch': ip_watch(False)
    elif a.action=='pause': pause_web()
    elif a.action in ('resume','recover-web'): resume_web(a.capacity)
    elif a.action=='web-status': web_status()
    elif a.action=='doctor': doctor()
    elif a.action=='configure-all': configure_all()
    elif a.action=='configure': configure_dr()
    elif a.action=='verify': verify_dr()
    elif a.action=='smoke': smoke_dr()
    elif a.action=='backup': sudo_run(['/usr/local/sbin/hotel-dr-db','backup'])
    elif a.action=='export':
        confirm('장애 복구용 export를 생성합니다. 로컬 복제를 중단하므로 이후 데이터 동기화가 멈춥니다.'); sudo_run(['/usr/local/sbin/hotel-dr-db','export'])
    elif a.action=='refresh-ip':
        sync_ip(override=a.public_ip)
    elif a.action=='inventory': inventory()
    elif a.action=='destroy': destroy()
    elif a.action=='reset-local': reset_local()
if __name__=='__main__':
    try: main()
    except (subprocess.CalledProcessError,FileNotFoundError,ValueError,KeyError) as e: sys.exit('Failed: '+str(e)+'; inspect actual state before retrying.')
    except KeyboardInterrupt: sys.exit('중단: 적용 중이었다면 실제 AWS/로컬 상태를 확인하세요.')
