#!/usr/bin/env python3
"""Run as root on dedicated Rocky DR server. No credentials in argv."""
import gzip, json, os, re, subprocess, sys, time, tempfile, shutil, fcntl
from pathlib import Path
C = json.loads(Path('/etc/hotel-dr/config.json').read_text())
DB=C['db_name']; HOST=C['rds_host']; PORT='13306'; CA='/etc/pki/tls/certs/hotel-rds-ca.pem'
ROOT=Path('/backup/mariadb'); INIT=ROOT/'initial'; DAILY=ROOT/'daily'
if not re.fullmatch(r'[A-Za-z][A-Za-z0-9_]{0,63}', DB): raise SystemExit('Invalid DB identifier')
BASE=['mariadb','--connect-timeout=5','--batch','--raw']
def run(args, *, password=None, **kw):
    env=os.environ.copy(); env.pop('MYSQL_PWD',None)
    if password is not None: env['MYSQL_PWD']=password
    return subprocess.run(args, env=env, check=True, **kw)
# [DR 추가] DB 접속: 로컬은 root 소켓, 원격은 TLS 검증을 포함한 터널 사용.
def query(sql, remote=False, password=None, headers=False):
    args=BASE.copy()
    if not headers: args+=['--skip-column-names']
    if remote: args+=remote_args(C['db_user'])
    else: args+=['--protocol=socket','-uroot']
    return run(args,password=password,input=sql,text=True,stdout=subprocess.PIPE).stdout.strip()
def remote_args(user):
    return ['--protocol=tcp','-h',HOST,'-P',PORT,'-u',user,'--ssl','--ssl-ca='+CA,'--ssl-verify-server-cert']
def status():
    out=query('SHOW SLAVE STATUS;',headers=True).splitlines()
    return dict(zip(out[0].split('\t'),out[1].split('\t'))) if len(out)>1 else {}
def healthy(s):
    try: return s.get('Slave_IO_Running')=='Yes' and s.get('Slave_SQL_Running')=='Yes' and 0<=int(s['Seconds_Behind_Master'])<=30
    except (ValueError,KeyError): return False
def lit(s):
    return "'"+s.replace("'","''")+"'" # NO_BACKSLASH_ESCAPES set in same session

# [DR 추가] 초기 복제: RDS binlog 보존 설정, 복제 계정, 초기 덤프와 좌표로 복제 시작.
def bootstrap():
    admin=os.environ['HOTEL_ADMIN']; repl=os.environ['HOTEL_REPL']
    if not 8<=len(repl)<=32 or any(not 32<=ord(c)<=126 for c in repl): raise SystemExit('Replication password: 8-32 printable ASCII characters')
    s=status()
    if s:
        if s.get('Master_Host')!=HOST or s.get('Master_User')!='hotel_dr_repl': raise SystemExit('Existing replication channel differs; do not overwrite')
        if s.get('Slave_IO_Running')!='Yes' or s.get('Slave_SQL_Running')!='Yes': query('START SLAVE;')
        print('Existing channel retained; verify credentials and lag'); return
    if query(f"SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name={lit(DB)};")!='0': raise SystemExit('Local DB already exists; inspect before resetting dedicated DR database')
    if not query('SELECT VERSION();',True,admin).startswith('11.8.'): raise SystemExit('Source MariaDB must be 11.8.x')
    if query('SELECT @@server_id;',True,admin)==query('SELECT @@server_id;'): raise SystemExit('Replica and source server_id must differ')
    query("CALL mysql.rds_set_configuration('binlog retention hours', 24);",True,admin)
    if query('SELECT @@log_bin;',True,admin)!='1': raise SystemExit('Source binary logging is disabled')
    # Existing account not silently changed. Test the supplied password before seeding.
    query("SET SESSION sql_mode='NO_BACKSLASH_ESCAPES'; CREATE USER IF NOT EXISTS 'hotel_dr_repl'@'%' IDENTIFIED BY "+lit(repl)+" REQUIRE SSL; GRANT REPLICATION SLAVE, REPLICATION CLIENT ON *.* TO 'hotel_dr_repl'@'%';",True,admin)
    run(BASE+remote_args('hotel_dr_repl')+['-e','SHOW MASTER STATUS'],password=repl,stdout=subprocess.DEVNULL)
    INIT.mkdir(parents=True,exist_ok=True,mode=0o700)
    dump=INIT/(time.strftime('%Y%m%d-%H%M%S')+'.sql')
    tmp=dump.with_suffix('.tmp')
    try:
        with tmp.open('wb') as out:
            run(['mariadb-dump','--single-transaction','--master-data=2','--skip-lock-tables','--hex-blob','--databases',DB]+remote_args(C['db_user']),password=admin,stdout=out)
        coords=None
        with tmp.open(errors='replace') as f:
            for line in f:
                m=re.search(r"MASTER_LOG_FILE\s*=\s*'([^']+)'\s*,\s*MASTER_LOG_POS\s*=\s*(\d+)",line)
                if line.startswith('--') and m: coords=m.groups(); break
        if not coords: raise SystemExit('No binlog coordinates in dump; not importing')
        tmp.replace(dump); dump.chmod(0o600)
    finally: tmp.unlink(missing_ok=True)
    with dump.open('rb') as f: run(['mariadb','--protocol=socket','-uroot'],stdin=f)
    sql="SET SESSION sql_mode='NO_BACKSLASH_ESCAPES'; CHANGE MASTER TO MASTER_HOST="+lit(HOST)+", MASTER_PORT=13306, MASTER_USER='hotel_dr_repl', MASTER_PASSWORD="+lit(repl)+", MASTER_LOG_FILE="+lit(coords[0])+", MASTER_LOG_POS="+coords[1]+", MASTER_USE_GTID=no, MASTER_SSL=1, MASTER_SSL_CA="+lit(CA)+", MASTER_SSL_VERIFY_SERVER_CERT=1; START SLAVE;"
    query(sql)
    print('Initial dump imported and replication started; run verify')

# [DR 추가] 복제 스레드와 지연 30초 이하, 읽기 전용 검증.
def verify():
    s=status()
    for k in ('Master_Host','Master_Port','Slave_IO_Running','Slave_SQL_Running','Seconds_Behind_Master','Last_IO_Errno','Last_SQL_Errno','Master_SSL_Allowed','Master_SSL_Verify_Server_Cert'):
        print(k+': '+s.get(k,'(missing)'))
    if not healthy(s): raise SystemExit('Replication unhealthy or lag >30 seconds')
    if query('SELECT @@read_only;')!='1': raise SystemExit('Replica is not read-only')
    print('OK: replica read-only and both threads healthy')

# [DR 추가] 정상 복제본의 논리 백업을 압축하고 정기 백업 7일 보존.
def backup():
    verify(); DAILY.mkdir(parents=True,exist_ok=True,mode=0o700)
    target=DAILY/(time.strftime('%Y%m%d-%H%M%S')+'.sql.gz')
    fd,name=tempfile.mkstemp(dir=DAILY,prefix='.dump-'); os.close(fd)
    try:
        with gzip.open(name,'wb') as out, tempfile.TemporaryFile() as raw:
            run(['mariadb-dump','--protocol=socket','-uroot','--single-transaction','--skip-lock-tables','--hex-blob',DB],stdout=raw)
            raw.seek(0); shutil.copyfileobj(raw,out)
        os.replace(name,target)
        for f in DAILY.glob('*.sql.gz'):
            if time.time()-f.stat().st_mtime>7*86400: f.unlink()
        print('Backup:',target)
    finally: Path(name).unlink(missing_ok=True)

# [DR 추가] 쓰기 중단 상태에서 건수 비교 및 별도 임시 DB 복원 후 정리.
def smoke():
    verify(); admin=os.environ['HOTEL_ADMIN']
    sql=f'SELECT (SELECT COUNT(*) FROM `{DB}`.users), (SELECT COUNT(*) FROM `{DB}`.rooms), (SELECT COUNT(*) FROM `{DB}`.reservations);'
    # Wait for the specific source binlog position, not just Seconds_Behind_Master.
    pos=query('SHOW MASTER STATUS;',True,admin).split('\t')
    if len(pos)<2 or not pos[1].isdigit(): raise SystemExit('Cannot read source binlog position')
    waited=query(f'SELECT MASTER_POS_WAIT({lit(pos[0])}, {pos[1]}, 120);')
    if not waited.isdigit(): raise SystemExit('Replica did not reach source binlog position')
    a=query(sql,True,admin); b=query(sql)
    print('Source users/rooms/reservations:',a); print('Replica users/rooms/reservations:',b)
    if a!=b: raise SystemExit('Counts differ; stop writes and retry after catch-up')
    backup()
    # Restore to unique scratch database, never overwrite replica.
    f=max(DAILY.glob('*.sql.gz'),key=lambda p:p.stat().st_mtime)
    scratch='hotel_dr_smoke_'+str(time.time_ns())
    query(f'CREATE DATABASE `{scratch}`;')
    try:
        # gzip.GzipFile.fileno exposes compressed bytes; decompress to a real temp file first.
        with gzip.open(f,'rb') as stream, tempfile.TemporaryFile() as raw:
            shutil.copyfileobj(stream,raw); raw.seek(0)
            run(['mariadb','--protocol=socket','-uroot',scratch],stdin=raw)
        c=query(sql.replace('`'+DB+'`','`'+scratch+'`'))
        print('Scratch restore counts:',c)
        if b!=c: raise SystemExit('Restore counts differ; stop writes and retry')
    finally: query(f'DROP DATABASE `{scratch}`;')
    print('OK: count comparison and scratch restore (not full data checksum)')

# [DR 추가] 장애 시 로컬 복제를 정지하고 수동 복구용 덤프 추출.
def export():
    # Do not require a healthy source during an outage; stop replication to freeze available data.
    if status(): query('STOP SLAVE;')
    path=ROOT/'recovery'; path.mkdir(parents=True,exist_ok=True,mode=0o700)
    target=path/(time.strftime('%Y%m%d-%H%M%S')+'.sql.gz')
    fd,name=tempfile.mkstemp(dir=path,prefix='.dump-'); os.close(fd)
    try:
        with gzip.open(name,'wb') as out, tempfile.TemporaryFile() as raw:
            run(['mariadb-dump','--protocol=socket','-uroot','--single-transaction','--skip-lock-tables','--hex-blob',DB],stdout=raw)
            raw.seek(0); shutil.copyfileobj(raw,out)
        os.replace(name,target)
        print('Recovery export:',target,'; replication stopped; actual RPO unknown')
    finally: Path(name).unlink(missing_ok=True)

# [DR 추가] 전용 로컬 DB 및 백업 삭제. AWS 데이터에는 접근하지 않음.
def reset():
    if os.environ.get('HOTEL_RESET')!='DELETE-HOTEL-DR': raise SystemExit('Explicit reset confirmation required')
    if status(): query('STOP SLAVE; RESET SLAVE ALL;')
    query(f'DROP DATABASE IF EXISTS `{DB}`;')
    query('RESET MASTER;') # dedicated local binlogs only
    shutil.rmtree(ROOT,ignore_errors=False) if ROOT.exists() else None
    print('Dedicated replica DB and backup files removed')

if __name__=='__main__':
    os.umask(0o077)
    actions={'bootstrap':bootstrap,'verify':verify,'backup':backup,'smoke':smoke,'export':export,'reset':reset}
    # Serialize timer/manual DB work so backup/reset/smoke cannot overlap.
    with open('/run/lock/hotel-dr-db.lock','a') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        actions[sys.argv[1]]()
