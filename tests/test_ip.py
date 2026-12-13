"""Offline tests for IP selection and exact-scope AWS API synchronization."""
import importlib.util, pathlib, tempfile, unittest, subprocess
from unittest.mock import patch
ROOT=pathlib.Path(__file__).resolve().parents[1]
spec=importlib.util.spec_from_file_location('dr_ip',ROOT/'dr.py'); dr=importlib.util.module_from_spec(spec); spec.loader.exec_module(dr)
class IpSync(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.var=pathlib.Path(self.tmp.name)/'vars.json'
        self.initial={'project_name':'Hotel','enable_dr':True,'dr_source_cidr':'8.8.8.8/32','desired_capacity':2,'db_password':'preserve-me'}
        dr.write(self.var,self.initial)
        self.o={'enabled':True,'bastion_id':'i-abc','bastion_ip':'54.116.238.59'}
        self.sg='sg-abc'; self.rules={'8.8.8.8/32':'sgr-old'}; self.calls=[]; self.shared=False; self.bad=False
        for name,value in {'VAR':self.var,'cfg':lambda:dr.private_json(self.var),'outputs':lambda:self.o,'state_sg':lambda:self.sg,'detect_public_ip':lambda:'1.1.1.1','aws_json':self.aws_json,'aws':self.aws}.items():
            p=patch.object(dr,name,value); p.start(); self.addCleanup(p.stop)
    def aws_json(self,*a):
        if a[1]=='describe-instances': return {'Reservations':[{'Instances':[{'State':{'Name':'running'},'PublicIpAddress':self.o['bastion_ip'],'SecurityGroups':[{'GroupId':self.sg}],'VpcId':'vpc-abc'}]}]}
        if a[1]=='describe-security-groups': return {'SecurityGroups':[{'GroupName':'Hotel-DR-SSH-SG','VpcId':'vpc-abc'}]}
        if a[1]=='describe-network-interfaces': return {'NetworkInterfaces':[{'Attachment':{'InstanceId':'i-other' if self.shared else 'i-abc'}}]}
        if a[1]=='describe-security-group-rules':
            return {'SecurityGroupRules':[{'IsEgress':False,'GroupId':self.sg,'IpProtocol':'tcp','FromPort':22,'ToPort':22,'CidrIpv4':c,'SecurityGroupRuleId':r} for c,r in self.rules.items()]+([{'IsEgress':False,'GroupId':self.sg,'IpProtocol':'tcp','FromPort':80,'ToPort':80,'CidrIpv4':'1.1.1.1/32','SecurityGroupRuleId':'sgr-bad'}] if self.bad else [])}
        raise AssertionError(a)
    def aws(self,*a,**kwargs):
        self.calls.append(a)
        self.assertEqual(a[:1],('ec2',))
        self.assertEqual(a[3],self.sg)
        if a[1]=='authorize-security-group-ingress': self.rules[a[-1]]='sgr-'+str(len(self.calls))
        elif a[1]=='revoke-security-group-ingress':
            for c,r in list(self.rules.items()):
                if r==a[-1]: del self.rules[c]
        else: raise AssertionError(a)
    def test_auto_rotate_preserves_other_config(self):
        dr.sync_ip(); self.assertEqual(set(self.rules),{'1.1.1.1/32'}); self.assertEqual([x[1] for x in self.calls],['authorize-security-group-ingress','revoke-security-group-ingress']); v=dr.cfg(); self.assertEqual(v['db_password'],'preserve-me'); self.assertEqual(v['desired_capacity'],2); self.assertEqual(v['dr_ip_mode'],'auto')
        with patch.object(dr,'detect_public_ip',return_value='9.9.9.9'): dr.sync_ip()
        self.assertEqual(set(self.rules),{'9.9.9.9/32'})
    def test_trusted_kept(self):
        dr.write(self.var,dict(self.initial,dr_trusted_cidrs=['8.8.8.8/32'])); dr.sync_ip(); self.assertEqual(set(self.rules),{'1.1.1.1/32','8.8.8.8/32'}); self.assertEqual(len(self.calls),1)
    def test_unchanged_no_mutation(self):
        with patch.object(dr,'detect_public_ip',return_value='8.8.8.8'): dr.sync_ip()
        self.assertEqual(self.calls,[])
    def test_invalid_ip_no_mutation(self):
        for ip in ['0.0.0.0/0','192.168.0.1','::1','224.0.0.1','8.8.8.8/24']:
            with self.assertRaises(ValueError): dr.sync_ip(override=ip)
        self.assertEqual(self.calls,[]); self.assertEqual(dr.cfg(),self.initial)
    def test_lookup_failure_no_mutation(self):
        with patch.object(dr,'detect_public_ip',side_effect=SystemExit('offline')):
            with self.assertRaises(SystemExit): dr.sync_ip()
        self.assertEqual(self.calls,[]); self.assertEqual(dr.cfg(),self.initial)
    def test_add_failure_keeps_old(self):
        with patch.object(dr,'aws',side_effect=subprocess.CalledProcessError(1,['aws'])):
            with self.assertRaises(subprocess.CalledProcessError): dr.sync_ip()
        self.assertEqual(set(self.rules),{'8.8.8.8/32'}); self.assertEqual(dr.cfg(),self.initial)
    def test_shared_sg_rejected(self):
        self.shared=True
        with self.assertRaises(SystemExit): dr.sync_ip()
        self.assertEqual(self.calls,[])
    def test_unexpected_rule_rejected(self):
        self.bad=True
        with self.assertRaises(SystemExit): dr.sync_ip()
        self.assertEqual(self.calls,[])
    def test_manual(self):
        dr.write(self.var,dict(self.initial,dr_ip_mode='manual')); dr.sync_ip(); self.assertEqual(self.calls,[])
    def test_preflight_failure_does_not_pause(self):
        with patch.object(dr,'preflight',side_effect=SystemExit('blocked')),patch.object(dr,'pause_web') as pause:
            with self.assertRaises(SystemExit): dr.configure_all()
            pause.assert_not_called()
    def test_key_lines(self):
        self.assertEqual(dr.key_lines('1.1.1.1 ssh-ed25519 AAA comment\n8.8.8.8 ssh-ed25519 BBB\n1.1.1.1 ssh-ed25519 AAA','1.1.1.1'),['1.1.1.1 ssh-ed25519 AAA'])
if __name__=='__main__': unittest.main()
