"""Offline tests for the training progress collector. No actual GPU, logs or SSH needed."""
import json
import os
from pathlib import Path
import runpy
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

COLLECTOR = Path(__file__).resolve().parents[1] / 'monitor_web_thermal.py'
if __name__ == '__main__' and len(sys.argv) > 1 and not sys.argv[1].startswith('-'):
    COLLECTOR = Path(sys.argv.pop(1))


class TaskProgressTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.env = {'__name__': 'unit_tests'}
        exec(runpy.run_path(str(COLLECTOR))['COLLECTOR'], cls.env)

    def setUp(self):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.root = Path(td.name).resolve()
        self.out = self.root / 'run'
        self.out.mkdir()
        self.now = time.time()
        self.commands = {}
        self.owners = {11:'trainer', 12:'trainer', 13:'other', 14:'trainer'}
        self.gpu = [dict(index=i, available=True, processes=[], compute_users=[]) for i in range(4)]
        self.gpu[1]['processes'] = [dict(pid=11, type='C', user='trainer'), dict(pid=13, type='C', user='other')]
        self.gpu[2]['processes'] = [dict(pid=14, type='G', user='trainer')]
        guard = patch.dict(self.env, {
            'DETAIL_USER': 'trainer', 'USER_ROOTS': (self.root,), 'owned': lambda p: p.exists(),
            'process_owner': self.owners.get, 'proc_details': self.commands.get,
            'gpu_status': lambda: self.gpu,
        })
        guard.start()
        self.addCleanup(guard.stop)

    def read(self, name, text, totals=None):
        return self.env['parse_progress'](Path(name), text, totals or {}, 11)

    def job(self, *args):
        self.commands[11] = (['python', 'train.py', '--output-dir', str(self.out), *args], self.root, 12, [])
        return self.env['live_tasks'](self.gpu, [], self.now)[0]

    def test_epochs_are_not_batches(self):
        for line in ('Epoch: [7/30] [99/512]', 'epoch 7 of 30, 99/512 [01:00<02:40, 2.50it/s]',
                     'Epoch 7/30\n100%|██| 512/512 [00:11, 45it/s]', 'Epoch [7][99/512]'):
            r = self.read('train.log', line, {'epoch':30})
            self.assertEqual((r['current'],r['total'],r['unit']), (7,30,'epoch'))
        self.assertIsNone(self.read('train.log', '99/512 [01:00<02:40, 2.50it/s]', {'epoch':30}))
        self.assertIsNone(self.read('train.log', 'validation 22/30 [00:20<00:35, 2.5it/s]'))

    def test_tqdm_line_rewrite_and_numbers(self):
        line = 'Train: 5%| | 4/100 [00:03<01:00, 8it/s]\rTrain: 15%| | 15/100 [00:06<01:02, 2.00s/it, loss=1.2e-4]'
        result = self.read('train.log', line)
        self.assertEqual((result['current'],result['total'],result['speed']), (15,100,0.5))
        self.assertAlmostEqual(result['loss'],0.00012)
        self.assertEqual(self.read('train.log','Step 23 / 99')['unit'], 'step')
        self.assertEqual(self.read('train.log','iteration 456/900')['unit'], 'iteration')

    def test_tqdm_percentage_is_not_a_counter(self):
        for line, unit, current, total in [
            ('Epochs: 35%|###| 7/20 [00:01<00:20, 1it/s]', 'epoch', 7, 20),
            ('Steps: 25%|##| 250/1000 [00:10<00:30, 25it/s]', 'step', 250, 1000),
            ('Iterations: 8.7%|#| 87/1000 [04:00<22:01,2.8s/it]', 'iteration', 87, 1000),
            ('Epoch 3/10: 25%|#| 50/200 [00:50, 1it/s]', 'epoch', 3, 10),
        ]:
            for totals in ({}, {unit:total}):
                r = self.read('train.log', line, totals)
                self.assertEqual((r['current'],r['total'],r['unit']), (current,total,unit))
        self.assertIsNone(self.read('train.log', 'Epoch 4.3/8', {'epoch':8}))
        self.assertIsNone(self.read('train.log', 'Steps: 25%'))
        self.assertIsNone(self.read('train.log', 'Batches: 6/100 [00:02, 33it/s]'))

    def test_international_counters_and_bare_ratios(self):
        for line in ('Epoch [7]/[30]', '第 7 轮，共 30 轮', '第7/30轮', '轮次 7 / 30', 'current_epoch = 7/30'):
            r = self.read('train.log',line)
            self.assertEqual((r['current'],r['total'],r['unit']), (7,30,'epoch'), line)
        self.assertEqual(self.read('train.log','第 62 步，共 100 步')['unit'], 'step')
        self.assertEqual(self.read('train.log','global_step: 62/100')['unit'], 'step')
        self.assertEqual(self.read('train.log','42/100 loss 0.7', {'iteration':100})['current'],42)
        self.assertIsNone(self.read('train.log', '42/100 loss 0.7', {'epoch':100}))
        self.assertIsNone(self.read('train.log', '12/13/2026 14:02:00', {'step':13}))

    def test_trainer_state_jsonl_and_csv(self):
        state = self.read('trainer_state.json', '{"global_step":47,"max_steps":100,"epoch":0.47}')
        self.assertEqual((state['current'],state['total'],state['unit']),(47,100,'step'))
        rec = self.read('metrics.jsonl', '{"iteration":17,"loss":0.2}\n{"iteration":', {'iteration':75})
        self.assertEqual((rec['current'],rec['total']),(17,75))
        self.assertEqual(self.read('results.csv','epoch,loss\n2,0.2\n3,0.1',{'epoch':9})['current'],3)
        self.assertIsNone(self.read('status.json','{"owner":"other","iteration":55}'))
        self.assertIsNone(self.read('status.json','{"pid":99,"step":7}'))

    def test_unknown_stale_malformed_and_unsafe_logs(self):
        stale=self.out/'train.log'
        stale.write_text('Epoch 12/80')
        os.utime(stale, (self.now-300, self.now-300))
        (self.out/'status.json').write_text('{')
        (self.out/'redirect').write_text('Epoch 20/80')
        (self.out/'training.log').symlink_to(self.out/'redirect')
        result=self.job('--epochs=80','--run-name','experiment')
        self.assertEqual((result['step'],result['total_steps'],result['scene']), (None,80,'experiment'))
        self.assertIsNone(result['percent'])
        self.assertIsNone(self.env['progress_file'](self.out/'training.log'))

    def test_live_process_filter_and_dedup(self):
        self.gpu[3]['processes'] = [dict(pid=11,type='C+G',user='trainer')]
        (self.out/'progress.json').write_text('{"current_epoch":2,"total_epochs":6}')
        self.job()
        all_jobs = self.env['live_tasks'](self.gpu, [], self.now)
        self.assertEqual(len(all_jobs),1)
        self.assertEqual(all_jobs[0]['gpu_indices'],[1,3])
        self.assertEqual(all_jobs[0]['unit'],'epoch')
        known = [dict(scene='Existing',method='Legacy',pid=12,trainer_pid=11,gpu='2')]
        self.assertEqual(len(self.env['live_tasks'](self.gpu,known,self.now)),1)
        self.owners[11]='other'
        self.commands.clear()
        self.assertEqual(self.env['live_tasks'](self.gpu,[],self.now),[])

    def test_resumed_plan_and_stage_transition(self):
        names = [('alpha',200),('beta',750),('omega',2000)]
        folder = self.out/'trial'/'Y'/'Scene'
        stages = []
        for i,(name,end) in enumerate(names):
            dest = folder / name
            dest.mkdir(parents=True)
            argv = ['python','train.py','-m',str(dest),'--iterations',str(end)]
            if i:
                argv.extend(['--resume',str(folder/names[i-1][0]/'resume.pt')])
            stages.append([name,argv])
        stages.append(['render',['python','render.py','-m',str(folder/'omega'),'--iteration','2000']])
        plan = {'runs':[{'scene':'Scene','arms':{'Y':{'gpu':0,'jobs':stages}}}]}
        (self.out/'plan.json').write_text(json.dumps(plan))
        prior_id=None
        for i,step in [(1,700),(2,780)]:
            name,end=names[i]
            (folder/(name+'.log')).write_text(f'Train: 80%| | {step}/{end} [01:02<02:03, 2.5it/s, loss=1.7]')
            self.commands[11]=(stages[i][1],self.root,120,[])
            r=self.env['live_tasks'](self.gpu,[],self.now)[0]
            self.assertEqual((r['scene'],r['gpu'],r['step'],r['total_steps']),('Scene','1',step,2000))
            start=names[i-1][1]
            self.assertEqual((r['iteration'],r['iterations']),(step-start,end-start))
            self.assertEqual(r['stages'][i]['status'],'current')
            self.assertEqual(r['stages'][-1]['status'],'planned')
            if prior_id:self.assertEqual(r['task_id'],prior_id)
            prior_id=r['task_id']

    def test_mixed_units_keep_independent_progress(self):
        (self.out/'train.log').write_text('Epoch 2/20')
        self.job('--epochs','20')
        self.gpu[3]['processes']=[dict(pid=12,type='C',user='trainer')]
        self.commands[12]=(['python','learner.py','--max-steps=400'],self.root,50,[])
        sample=self.env['sample'](self.root)
        self.assertEqual(len(sample['jobs']),2)
        self.assertIsNone(sample['percent'])
        self.assertEqual(sample['jobs'][0]['step'],2)
        self.assertEqual(sample['jobs'][1]['total_steps'],400)
        self.assertNotIn(str(self.root),json.dumps(sample['jobs']))

    def test_distributed_workers_and_independent_runs(self):
        (self.out/'progress.json').write_text('{"epoch":3,"total_epochs":8,"trainer_pid":11}')
        self.gpu[3]['processes'] = [dict(pid=12, type='C', user='trainer')]
        args = ['python','-m','demo.train','--output_dir',str(self.out),'--run-name','Parallel']
        self.commands[11] = (args+['--local-rank=0'], self.root, 20, [])
        self.commands[12] = (args+['--local_rank','1'], self.root, 20, [])
        found = self.env['live_tasks'](self.gpu, [], self.now)
        self.assertEqual(len(found),1)
        self.assertEqual((found[0]['gpu_indices'],found[0]['step']),([1,3],3))
        self.commands[12] = (args, self.root, 20, [])
        found = self.env['live_tasks'](self.gpu, [], self.now)
        self.assertEqual(len(found),2)
        self.assertIsNone(found[1]['step'])

    def test_explicit_log_and_config(self):
        (self.out/'config.json').write_text('{"num_epochs":90}')
        (self.root/'experiment.log').write_text('Epoch [7][25/400] loss=1.6')
        r = self.job('--log-file=experiment.log')
        self.assertEqual((r['unit'],r['step'],r['total_steps']),('epoch',7,90))
        r = self.job('--log-file=experiment.log','--num-train-epochs','40')
        self.assertEqual(r['total_steps'],40)
        (self.out/'status.json').write_text('{"epoch":88,"total_epochs":90,"status":"complete"}')
        self.assertIsNone(self.job('--epochs=90')['step'])

    def test_unavailable_metadata_does_not_drop_trainer(self):
        jobs=self.env['live_tasks'](self.gpu,[],self.now)
        self.assertEqual([j['pid'] for j in jobs],[11])
        self.assertIsNone(jobs[0]['step'])

    def test_legacy_runs_keep_explicit_progress_without_inventing_a_goal(self):
        def legacy(method, **fields):
            folder = self.root / method / 'demo'
            folder.mkdir(parents=True, exist_ok=True)
            state = dict(status='running', pid=11, stage='train', **fields)
            (folder/'status.json').write_text(json.dumps(state))
            with patch.dict(self.env, {'alive':lambda pid:pid==11}):
                return self.env['job_state'](self.root,method,'demo',self.now)

        resumed = legacy('MFTG', phase='thermal', iteration=7, iterations=40)
        self.assertEqual((resumed['step'],resumed['total_steps']), (47,80))
        epoch = legacy('Custom', epoch=2, total_epochs=100)
        self.assertEqual((epoch['step'],epoch['total_steps'],epoch['unit']), (2,100,'epoch'))
        unknown = legacy('Custom', iteration=18)
        self.assertEqual(unknown['step'],18)
        self.assertIsNone(unknown['total_steps'])
        self.assertIsNone(unknown['percent'])
        waiting = legacy('Custom', iterations=100)
        self.assertIsNone(waiting['step'])
        self.assertIsNone(waiting['percent'])
        self.assertIsNone(legacy('Custom',owner='other',iterations=100))


if __name__ == '__main__':
    unittest.main()
