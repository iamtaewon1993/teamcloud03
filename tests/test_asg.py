"""No AWS access. Simulate ASG API and verify recovery behavior."""
import importlib.util, pathlib, tempfile, unittest
from unittest.mock import patch
ROOT=pathlib.Path(__file__).resolve().parents[1]
spec=importlib.util.spec_from_file_location('dr', ROOT/'dr.py'); dr=importlib.util.module_from_spec(spec); spec.loader.exec_module(dr)
class Recovery(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.var=pathlib.Path(self.tmp.name)/'config.json'; self.pause=pathlib.Path(self.tmp.name)/'pause.json'
        dr.write(self.var,{'desired_capacity':2})
        self.o={'asg_name':'Hotel-ASG','rds_id':'hotel-rds','rds_host':'hotel.example','bastion_id':'i-bastion'}
        self.g={'AutoScalingGroupName':'Hotel-ASG','AutoScalingGroupARN':'arn:mock','MinSize':1,'MaxSize':2,'DesiredCapacity':2,'LaunchTemplate':{'LaunchTemplateId':'lt-mock','Version':'2'},'TargetGroupARNs':['tg-mock'],'Instances':[]}
        self.set_group(2); self.calls=[]
        for name,value in {'VAR':self.var,'PAUSE':self.pause,'outputs':lambda:self.o,'group':lambda o:self.g,'cfg':lambda:dr.private_json(self.var),'web_snapshot':lambda o,g:{'tg-mock':{i['InstanceId']:'healthy' for i in g['Instances']}},'aws':self.aws,'confirm':lambda *a,**k:None}.items():
            p=patch.object(dr,name,value); p.start(); self.addCleanup(p.stop)
    def set_group(self,n):
        self.g.update(MinSize=0 if n==0 else 1,DesiredCapacity=n,Instances=[{'InstanceId':f'i-{i}','LifecycleState':'InService','HealthStatus':'Healthy'} for i in range(n)])
    def aws(self,*args,**kw):
        self.calls.append(args); self.assertEqual(args[:2],('autoscaling','update-auto-scaling-group')); self.set_group(int(args[-1]))
    def test_roundtrip_two(self):
        dr.pause_web(False); self.assertEqual(dr.private_json(self.pause)['desired_capacity'],2); self.assertEqual(self.g['DesiredCapacity'],0)
        dr.resume_web(approve=False); self.assertEqual(self.g['DesiredCapacity'],2); self.assertEqual(dr.private_json(self.var)['desired_capacity'],2); self.assertFalse(self.pause.exists())
    def test_roundtrip_one(self):
        self.set_group(1); dr.pause_web(False); dr.resume_web(approve=False); self.assertEqual(self.g['DesiredCapacity'],1)
    def test_legacy_zero(self):
        self.set_group(0); dr.write(self.var,{'desired_capacity':0}); dr.resume_web(approve=False); self.assertEqual(self.g['DesiredCapacity'],2)
    def test_override(self):
        self.set_group(1); dr.resume_web(2,False); self.assertEqual(self.g['DesiredCapacity'],2)
    def test_alb_required(self):
        self.assertFalse(dr.ready(self.g,{'tg-mock':{'i-0':'healthy','i-1':'unhealthy'}},2)); self.assertFalse(dr.ready(self.g,{},2))
    def test_stale_pause_rejected(self):
        dr.write(self.pause,{'asg_name':'Other','desired_capacity':2}); self.assertRaises(SystemExit,dr.resume_web,approve=False)
    def test_restore_after_failure(self):
        with patch.object(dr,'preflight'),patch.object(dr,'configure_dr',side_effect=RuntimeError('simulated Ansible error')):
            with self.assertRaises(RuntimeError): dr.configure_all()
        self.assertEqual(self.g['DesiredCapacity'],2); self.assertFalse(self.pause.exists())
    def test_non_asg_target_blocks_pause(self):
        with patch.object(dr,'web_snapshot',return_value={'tg-mock':{'i-independent':'healthy'}}):
            self.assertRaises(SystemExit,dr.pause_web,False)
        self.assertFalse(self.calls)
    def test_suspended_process_rejected(self):
        self.g['SuspendedProcesses']=[{'ProcessName':'Launch'}]; self.assertRaises(SystemExit,dr.resume_web,approve=False); self.assertFalse(self.calls)
if __name__=='__main__': unittest.main()
