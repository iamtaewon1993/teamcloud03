"""Verify trust-on-SSM pinning logic without SSH binaries or AWS credentials."""
import importlib.util, pathlib, tempfile, unittest, subprocess
from unittest.mock import patch
ROOT=pathlib.Path(__file__).resolve().parents[1]
spec=importlib.util.spec_from_file_location('dr_discover',ROOT/'dr.py'); dr=importlib.util.module_from_spec(spec); spec.loader.exec_module(dr)
class Discover(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup); d=pathlib.Path(self.tmp.name)
        self.key=d/'key'; self.key.write_text('fake private key'); self.known=d/'known'; self.cred=d/'cred'; self.generated=d/'generated'
        self.old='SHA256:'+'A'*43; self.new='SHA256:'+'B'*43; self.ip='8.8.8.8'; self.calls=[]; self.fail=False
        self.o={'enabled':True,'bastion_ip':self.ip,'bastion_id':'i-new'}
        self.known.write_text(self.ip+' ssh-ed25519 OLD\n'); dr.write(self.cred,{'trusted_bastion_fingerprint':self.old,'trusted_bastion_id':'i-new'})
        for name,value in {'KEY':self.key,'KNOWN':self.known,'CRED':self.cred,'GENERATED':self.generated,'outputs':lambda:dict(self.o),'sync_ip':lambda o:None,'cfg':lambda:{'dr_source_cidr':self.ip+'/32'},'fingerprint':lambda line:self.old if line.endswith('OLD') else self.new,'run':self.fake_run,'retry_call':lambda fn,label:fn()}.items():
            p=patch.object(dr,name,value); p.start(); self.addCleanup(p.stop)
    def fake_run(self,args,**kw):
        self.calls.append(args)
        if args[0]=='ssh-keyscan': return subprocess.CompletedProcess(args,0,self.ip+' ssh-ed25519 NEW\n')
        if args[0]=='ssh':
            if self.fail: raise subprocess.CalledProcessError(255,args)
            return subprocess.CompletedProcess(args,0,'8.8.8.8 12345 10.0.0.1 22\n')
        raise AssertionError(args)
    def test_cached_match_no_scan(self):
        dr.discover(); self.assertEqual([c[0] for c in self.calls],['ssh']); self.assertTrue(self.generated.exists()); self.assertIn('StrictHostKeyChecking=yes',self.calls[0]); self.assertIn('GlobalKnownHostsFile=/dev/null',self.calls[0])
    def test_new_bastion_reverify(self):
        self.o['bastion_id']='i-replacement'
        with patch('builtins.input',return_value=self.new): dr.discover()
        self.assertEqual([c[0] for c in self.calls],['ssh-keyscan','ssh']); self.assertEqual(dr.private_json(self.cred)['trusted_bastion_id'],'i-replacement'); self.assertIn('NEW',self.known.read_text())
    def test_mismatch_fails_closed(self):
        self.known.write_text(self.ip+' ssh-ed25519 OTHER\n')
        with self.assertRaises(SystemExit): dr.discover()
        self.assertEqual([c[0] for c in self.calls],['ssh-keyscan']); self.assertFalse(self.generated.exists()); self.assertIn('OTHER',self.known.read_text())
    def test_login_failure_does_not_replace_trust(self):
        self.fail=True; self.o['bastion_id']='i-replacement'
        with patch('builtins.input',return_value=self.new):
            with self.assertRaises(subprocess.CalledProcessError): dr.discover()
        self.assertIn('OLD',self.known.read_text()); self.assertFalse(self.generated.exists()); self.assertEqual(dr.private_json(self.cred)['trusted_bastion_fingerprint'],self.old)
    def test_ssm_public_key_file(self):
        p=self.key.parent/'host.pub'; p.write_text('ssh-ed25519 NEW comment'); self.o['bastion_id']='i-replacement'
        with patch('builtins.input',return_value=self.new): dr.discover(p)
        self.assertEqual([c[0] for c in self.calls],['ssh']); self.assertIn('NEW',self.known.read_text())
if __name__=='__main__': unittest.main()
