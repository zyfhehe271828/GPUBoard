#!/usr/bin/env python3
"""GPU and training monitoring via the existing Mac -> SSH -> server route.

Runs on the Mac (or locally on the server with --local).  The process itself
never opens files on the server: a small collector is executed there through
ssh and the JSON snapshots are rendered in the browser, so the phone only needs
Tailscale access to the Mac.
"""
import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import selectors
import shlex
import signal
import subprocess
import sys
import threading
import time

SETTINGS = Path(__file__).resolve().with_name("settings.local.json")
DEFAULT_PORT = 8765

# Executed on the server with ``python3 -u -c``.  Kept as a string so the Mac
# only needs this one file.  It must stay dependency free (no rich, no pandas).
COLLECTOR = r'''
from pathlib import Path
import json
import math
import os
import pwd
import re
import shutil
import subprocess
import sys
import time
import xml.etree.ElementTree as ET

# Only inspect tasks belonging to the account executing this collector.
DETAIL_USER = pwd.getpwuid(os.getuid()).pw_name


def process_owner(pid):
    try:
        proc = Path('/proc').joinpath(str(int(pid)))
        try:
            match = re.search(r'^Uid:\s+(\d+)', (proc / 'status').read_text(), re.MULTILINE)
            uid = int(match.group(1)) if match else proc.stat().st_uid
        except OSError:
            uid = proc.stat().st_uid
        try:
            return pwd.getpwuid(uid).pw_name
        except KeyError:
            return str(uid)
    except (OSError, ValueError, TypeError):
        return None


def owned(path):
    try:
        return path.stat().st_uid == pwd.getpwnam(DETAIL_USER).pw_uid
    except (OSError, KeyError):
        return False


def read_json(path):
    try:
        if not owned(path):
            return {}
        value = json.loads(path.read_text())
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def number(value):
    return value if isinstance(value, (int, float)) and math.isfinite(value) else None


def alive(pid):
    if not isinstance(pid, int) or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def unavailable_gpu(index):
    return dict(index=index, util=None, used=None, total=None, temp=None, name=None,
                processes=[], users=[], compute_users=[], busy=False, available=False,
                power=None, power_limit=None)


def partial_gpu_indices(attached):
    # The XML omits GPUs with unavailable handles. Device minor numbers need
    # not match the driver's indices, so match the surviving cards by UUID.
    try:
        result = subprocess.run(
            ['nvidia-smi', '--query-gpu=index,uuid', '--format=csv,noheader,nounits'],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            universal_newlines=True, timeout=2, check=True)
    except (OSError, subprocess.SubprocessError):
        return {}
    mapping = {}
    for line in result.stdout.splitlines():
        index, _, uuid = line.partition(',')
        index, uuid = index.strip(), uuid.strip()
        if not index.isdecimal() or not uuid.startswith('GPU-'):
            continue
        index = int(index)
        if not 0 <= index < attached or uuid in mapping or index in mapping.values():
            return {}
        mapping[uuid] = index
    return mapping


def gpu_status():
    try:
        result = subprocess.run(
            ['nvidia-smi', '-q', '-x'],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            universal_newlines=True, timeout=3, check=True)
    except (OSError, subprocess.SubprocessError):
        return []
    try:
        root = ET.fromstring(result.stdout)
    except ET.ParseError:
        return []
    def numeric(element, path):
        match = re.match(r'^\s*([0-9]+(?:\.[0-9]+)?)', element.findtext(path) or '')
        return float(match.group(1)) if match else None
    nodes = root.findall('gpu')
    try:
        count = int(root.findtext('attached_gpus') or len(nodes))
    except ValueError:
        return []
    if not len(nodes) <= count <= 256:
        return []
    partial = len(nodes) < count
    indices = partial_gpu_indices(count) if partial and nodes else {}
    devices = [unavailable_gpu(index) for index in range(count)]
    for position, gpu in enumerate(nodes):
        index = indices.get(gpu.findtext('uuid')) if partial else position
        if index is None:
            continue
        if devices[index]['available']:
            return []
        processes = []
        for proc in gpu.findall('processes/process_info'):
            pid = numeric(proc, 'pid')
            if pid is None:
                continue
            pid = int(pid)
            processes.append(dict(pid=pid, user=process_owner(pid),
                                  name=Path(proc.findtext('process_name') or 'unknown').name,
                                  type=proc.findtext('type') or '?',
                                  used=numeric(proc, 'used_memory')))
        power = gpu.find('gpu_power_readings')
        if power is None:
            power = gpu.find('power_readings')
        devices[index] = dict(index=index, uuid=gpu.findtext('uuid'), name=gpu.findtext('product_name'),
            util=numeric(gpu, 'utilization/gpu_util'), used=numeric(gpu, 'fb_memory_usage/used'),
            total=numeric(gpu, 'fb_memory_usage/total'), temp=numeric(gpu, 'temperature/gpu_temp'),
            power=None if power is None else numeric(power, 'average_power_draw'),
            power_limit=None if power is None else numeric(power, 'current_power_limit'),
            processes=processes, users=sorted({p['user'] for p in processes if p['user']}),
            compute_users=sorted({p['user'] for p in processes if 'C' in p['type'] and p['user']}),
            busy=any('C' in p['type'] for p in processes), available=True)
    return devices


def planned_jobs(output, batch):
    planned = batch.get('jobs')
    if planned:
        return [dict(method=item['method'], scene=item['scene']) for item in planned
                if isinstance(item, dict) and isinstance(item.get('method'), str)
                and isinstance(item.get('scene'), str) and item['method'] and item['scene']]
    found = []
    for method in sorted(path for path in output.glob('*') if path.is_dir()):
        for scene in sorted(path for path in method.glob('*') if path.is_dir()):
            if (scene / 'status.json').is_file() or (scene / 'run_manifest.json').is_file():
                found.append(dict(method=method.name, scene=scene.name))
    return found


def job_state(output, method, scene, now):
    dest = output / method / scene
    try:
        dest.resolve().relative_to(output.resolve())
    except (OSError, ValueError):
        return None
    if not owned(dest):
        return None
    manifest = read_json(dest / 'run_manifest.json')
    state = read_json(dest / 'status.json')
    # A progress file alone is not evidence of a live task owned by this user.
    if (state.get('status') != 'running' or state.get('owner', DETAIL_USER) != DETAIL_USER
            or not isinstance(state.get('pid'), int) or process_owner(state['pid']) != DETAIL_USER):
        return None
    trainer_pid = count(state.get('trainer_pid'), True)
    if trainer_pid and process_owner(trainer_pid) != DETAIL_USER:
        return None
    phases = 2 if method == 'MFTG' else 1
    # Do not assume a fixed training budget in the absence of a manifest.
    iterations = count(state.get('iterations'), True) or count(manifest.get('iterations_per_stage'), True)
    status = state.get('status') or manifest.get('status') or 'queued'
    stage = clean_label(state.get('stage'), 'initializing')
    phase = clean_label(state.get('phase'), 'rgb' if method == 'MFTG' else 'joint')
    phase_index = state.get('phase_index') or (2 if phase == 'thermal' else 1)
    if manifest.get('status') == 'complete':
        status, stage, phase_index = 'complete', 'complete', phases
    if status == 'running' and not alive(state.get('pid')):
        status = 'interrupted'
    unit = 'iteration'
    total_steps = count(state.get('total_steps'), True) or (iterations * phases if iterations else None)
    step, iteration = count(state.get('step')), count(state.get('iteration'))
    if step is None and iteration is not None:
        if phases == 1 or phase_index == 1:
            step = iteration
        elif iterations and phase_index == 2:
            step = iterations + iteration
    if phases == 1 and iterations is None:
        progress = progress_record(state, {}, trainer_pid or state.get('pid'))
        if progress:
            unit = progress['unit']
            step, total_steps = progress['current'], progress['total']
            iteration, iterations = step, total_steps
    if total_steps and step is not None and step > total_steps:
        step = None
    speed = metric(state.get('speed')) if unit != 'epoch' else None
    eta = None
    if stage == 'train' and speed and speed > 0 and total_steps and step is not None:
        eta = (total_steps - step) / speed
    values = read_json(dest / 'results.json').get('ours_' + str(iterations)) or {}
    return dict(
        owner=DETAIL_USER, pid=state.get('pid'), trainer_pid=trainer_pid,
        method=method, scene=scene, gpu=None if state.get('gpu') is None else str(state['gpu']),
        status=status, stage=stage, phase=phase, phase_index=phase_index, phases=phases,
        iteration=iteration, iterations=iterations, step=step, total_steps=total_steps,
        unit=unit, percent=100.0 * step / total_steps if total_steps and step is not None else None,
        loss=number(state.get('loss')), speed=speed, eta_s=eta,
        elapsed_s=number(state.get('elapsed_s')),
        age=max(0.0, now - metric(state['updated_at'])) if metric(state.get('updated_at')) is not None else None,
        last_saved=count(state.get('last_saved')),
        validation={key: {name: metric(val) for name, val in row.items()}
                    for key, row in (state.get('validation') or {}).items() if isinstance(row, dict)}
                   if isinstance(state.get('validation'), dict) else {},
        metrics={key.replace('_', ' '): value for key, value in values.items()} if isinstance(values, dict) else {},
        error=state.get('error') or manifest.get('error'),
        last_line=str(state.get('last_line') or '')[-512:])


import csv
import hashlib
import stat

PROC_ROOT = Path('/proc')
USER_ROOTS = (Path('/data') / DETAIL_USER, Path('/home') / DETAIL_USER, Path.home())
OUTPUT_ARGS = ('--output_dir', '--output', '--output_path', '--model_path',
               '--save_dir', '--work_dir', '--run_dir', '--exp_dir', '--logdir',
               '--log_dir', '--checkpoint_dir', '--workspace', '-m', '-o', '--model')
TOTAL_ARGS = {
    'epoch': ('--epochs', '--max_epochs', '--num_epochs', '--num_train_epochs', '--n_epochs', '--total_epochs', '--max_train_epochs'),
    'step': ('--max_steps', '--num_steps', '--train_steps', '--total_steps', '--max_train_steps', '--steps'),
    'iteration': ('--iterations', '--iters', '--num_iters', '--max_iter', '--max_iters', '--max_iterations', '--total_iterations', '--num_iterations', '--total_iters')
}
COUNTERS = {
    'epoch': (('current_epoch', 'epoch', 'epoch_num'), ('epochs', 'max_epochs', 'num_epochs', 'total_epochs', 'num_train_epochs', 'max_epoch', 'total_epoch')),
    'step': (('global_step', 'current_step', 'step'), ('max_steps', 'num_steps', 'total_steps', 'max_train_steps', 'train_steps')),
    'iteration': (('iteration', 'iter', 'current_iteration'), ('iterations', 'max_iter', 'max_iters', 'total_iterations', 'num_iterations', 'total_iters', 'max_iterations'))
}
NUMERIC = r'[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?'
LABEL = r'(?<!\w)(?:(?:current|global)[ _-])?(epochs?|steps?|iters?|iterations?|轮次|轮数|迭代|步数)'
# Never read the percentage before a tqdm bar as the training counter.
COUNTER = re.compile(LABEL + r'\s*[:=#]?\s*\[?\s*(\d{1,12})(?!\d|[.,]\d|\s*%)(?:\s*\]?\s*(?:/|of)\s*\[?\s*(\d{1,12})(?!\d))?', re.I)
NAMED_BAR = re.compile(LABEL + r'\s*:?\s*\d+(?:\.\d+)?%\s*\|', re.I)
CHINESE = re.compile(r'第\s*(?:(\d{1,12})\s*/\s*(\d{1,12})\s*(轮|步)|(\d{1,12})\s*(轮|步)(?:[\s/，,（(]*共\s*(\d{1,12}))?)')
PAIR = re.compile(r'(?<![\d./])(\d{1,12})\s*/\s*(\d{1,12})(?![\d./])')
BAR = re.compile(PAIR.pattern + r'\s*\[([^\]\r\n]{0,350})\]')
RATE = re.compile('(' + NUMERIC + r')\s*(it/s|steps?/s|s/it)')
LOSS = re.compile(r'(?<![\w])(?:train[_/]?)?loss\s*[:= ]\s*(' + NUMERIC + ')', re.I)
ANSI = re.compile(r'\x1b\[[0-?]*[ -/]*[@-~]')


def count(value, positive=False):
    if isinstance(value, bool):
        return None
    try:
        n = float(value)
        if n.is_integer() and int(positive) <= n <= 10**12:
            return int(n)
    except (ValueError, TypeError, OverflowError):
        pass
    return None


def metric(value):
    try:
        n = float(value)
        return n if math.isfinite(n) and abs(n) < 1e20 else None
    except (ValueError, TypeError, OverflowError):
        return None


def arg(args, flags):
    aliases = [name.replace('-', '_') for name in flags]
    options = {}
    for i, item in enumerate(args):
        flag, sep, value = item.partition('=')
        name = flag.replace('-', '_')
        if name in aliases:
            if not sep:
                value = args[i+1] if i+1 < len(args) else ''
            if value and not value.startswith('-'):
                options[name] = value
    return next((options[k] for k in aliases if k in options), None)


def clean_label(value, fallback=''):
    value = str(value or '').rstrip('/').split('/')[-1]
    if not value or value in ('.', '..') or not re.fullmatch(r'[\w. +@()\-]{1,96}', value):
        return fallback
    return value


def safe_task_path(path):
    if not path:
        return None
    try:
        path = Path(path).resolve()
        if any(root in path.parents for root in USER_ROOTS) and owned(path):
            return path
    except (OSError, ValueError, RuntimeError):
        pass
    return None


def progress_file(path, since=0, limit=65536, whole=False):
    """Only read a bounded region of a verified regular file. Never tap pipes or terminals."""
    try:
        if path.is_symlink() or not safe_task_path(path):
            return None
        st = path.stat()
        if not stat.S_ISREG(st.st_mode) or st.st_mtime < since or (whole and st.st_size > limit):
            return None
        fd = os.open(str(path), os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
        with os.fdopen(fd, 'rb') as src:
            actual = os.fstat(src.fileno())
            if not stat.S_ISREG(actual.st_mode) or not os.path.samestat(st, actual):
                return None
            trimmed = st.st_size > limit
            header = src.readline(2048) if trimmed and path.suffix == '.csv' else b''
            if trimmed:
                src.seek(st.st_size - limit)
            data = src.read(limit)
            if trimmed and path.suffix in ('.csv', '.jsonl'):
                data = header + data.partition(b'\n')[2]
            return st.st_mtime, data.decode('utf-8', 'replace')
    except (OSError, ValueError, RuntimeError):
        return None


def json_object(text):
    try:
        obj = json.loads(text)
        return obj if isinstance(obj, dict) else {}
    except (ValueError, RecursionError):
        return {}


def progress_record(record, totals, pid):
    if not isinstance(record, dict):
        return None
    owner = record.get('owner')
    expected_pid = record.get('trainer_pid') or record.get('pid')
    if (owner and owner != DETAIL_USER) or (expected_pid and count(expected_pid) != pid):
        return None
    if record.get('status') in ('failed', 'interrupted', 'queued', 'complete', 'completed', 'finished'):
        return None
    candidates = []
    for unit, (keys, goals) in COUNTERS.items():
        current = next((count(record[k]) for k in keys if count(record.get(k)) is not None), None)
        if current is None:
            continue
        total = next((count(record[k], True) for k in goals if count(record.get(k), True)), totals.get(unit))
        if total and current > total:
            continue
        speed = metric(record.get('speed', record.get('it_per_s')))
        candidates.append(dict(unit=unit, current=current, total=total,
                               loss=metric(record.get('loss', record.get('train_loss'))),
                               speed=speed if speed and speed > 0 and unit != 'epoch' else None))
    return next((c for c in candidates if c['total']), candidates[0] if candidates else None)


def parse_progress(path, text, totals, pid):
    if path.suffix == '.json':
        return progress_record(json_object(text), totals, pid)
    if path.suffix == '.csv':
        try:
            rows = csv.DictReader(text.splitlines(), skipinitialspace=True)
            for row in reversed(list(rows)):
                found = progress_record({k.strip().lower(): v for k, v in row.items() if k}, totals, pid)
                if found:
                    return found
        except (ValueError, csv.Error):
            pass
        return None
    # tqdm rewrites a line using CR. Look for an explicit epoch before interpreting
    # an inner batch counter and never concatenate progress from different stages.
    last = {}
    for raw in reversed(text.splitlines()[-400:]):
        line = ANSI.sub('', raw[:2048]).strip()
        if not line:
            continue
        if line.startswith('{') or path.suffix == '.jsonl':
            record = json_object(line)
            found = progress_record(record, totals, pid)
            if found:
                if path.name == 'depth_curve.jsonl':
                    found['loss'] = None  # This is an auxiliary depth loss.
                last.setdefault(found['unit'], found)
            continue
        if re.match(r'^\[?(?:val(?:idation)?|eval(?:uat\w*)?|test(?:ing)?|render(?:ing)?|sanity checking|验证|评估)\b', line, re.I):
            continue
        match = COUNTER.search(line)
        chinese = CHINESE.search(line)
        bar = BAR.search(line)
        named = NAMED_BAR.search(line)
        if match or chinese:
            if match:
                label, current, goal = match.groups()
            else:
                label = chinese[3] or chinese[5]
                current, goal = chinese[1] or chinese[4], chinese[2] or chinese[6]
            label = label.lower()
            unit = 'epoch' if label.startswith(('epoch','轮')) else 'step' if label.startswith(('step','步')) else 'iteration'
            current, total = int(current), count(goal, True) or totals.get(unit)
        elif bar or named or totals:
            pair = bar or PAIR.search(line)
            if not pair:
                continue
            current, total = int(pair[1]), int(pair[2])
            if named:
                label = named[1].lower()
                unit = 'epoch' if label.startswith(('epoch','轮')) else 'step' if label.startswith(('step','步')) else 'iteration'
            else:
                # A bare ratio is ambiguous. Accept it only against a known
                # step budget, never as an epoch inferred from minibatches.
                unit = next((u for u in ('step','iteration') if totals.get(u) == total), None)
                if not unit:
                    if totals or not bar or re.search(r'\b(?:batch|batches|samples?)\b', line, re.I):
                        continue
                    unit = 'iteration'
        else:
            continue
        if unit in last or (total is not None and (not total or current > total)):
            continue
        rate, loss = RATE.search(line), LOSS.search(line)
        speed = metric(rate[1]) if rate and unit != 'epoch' else None
        if speed and rate[2] == 's/it':
            speed = 1 / speed if speed > 1e-12 else None
        last[unit] = dict(unit=unit, current=current, total=total, speed=speed if speed and speed > 0 else None,
                          loss=metric(loss[1]) if loss else None)
        if unit == 'epoch':
            break
    return last.get('epoch') or last.get('step') or last.get('iteration')


def program(argv):
    return next((Path(s).name for s in argv[:6] if s.endswith('.py')), '')


def run_plan(dest, script):
    """Use the run manifest only when a live command matches an exact output directory."""
    if not dest or not script:
        return None
    for folder in list(dest.parents)[:5]:
        data = progress_file(folder / 'plan.json', limit=524288, whole=True)
        if not data:
            continue
        plan = json_object(data[1])
        for run in (plan.get('runs') or [])[:128]:
            for arm, spec in (run.get('arms') or {}).items():
                stages, current, previous, chained = [], None, None, True
                for item in (spec.get('jobs') or [])[:64]:
                    if not isinstance(item, list) or len(item) != 2 or not isinstance(item[1], list):
                        continue
                    name, argv = item
                    if not all(isinstance(x, str) for x in argv):
                        continue
                    name = clean_label(name)
                    if not name:
                        continue
                    output = arg(argv, OUTPUT_ARGS)
                    path = Path(output) if output else None
                    if path == dest and program(argv) == script:
                        current = len(stages)
                    goal = count(arg(argv, TOTAL_ARGS['iteration'] + TOTAL_ARGS['step']), True)
                    if goal:
                        resume = arg(argv, ('--resume', '--resume_from_checkpoint', '--start_checkpoint'))
                        if previous is not None and (not resume or Path(resume).parent != previous[0] or goal <= previous[1]):
                            chained = False
                        previous = path, goal
                    stages.append(dict(name=name, goal=goal))
                if current is None:
                    continue
                for i, entry in enumerate(stages):
                    entry['status'] = 'previous' if i < current else 'current' if i == current else 'planned'
                goals = [s['goal'] for s in stages if s['goal']]
                before = [s['goal'] for s in stages[:current] if s['goal']]
                return dict(scene=clean_label(run.get('scene'), dest.parent.name), arm=clean_label(arm),
                            name=stages[current]['name'], stages=stages, position=current,
                            goal=stages[current]['goal'], offset=before[-1] if chained and before else 0,
                            total=goals[-1] if chained and goals else stages[current]['goal'])
    return None


def proc_details(pid):
    proc = PROC_ROOT / str(pid)
    if process_owner(pid) != DETAIL_USER:
        return None
    with (proc / 'cmdline').open('rb') as f:
        args = [v.decode('utf-8', 'replace') for v in f.read(65536).split(b'\0') if v]
    if not args:
        return None
    cwd = (proc / 'cwd').resolve()
    elapsed = None
    try:
        start = int((proc / 'stat').read_text().rsplit(')', 1)[1].split()[19])
        elapsed = max(0, float((PROC_ROOT / 'uptime').read_text().split()[0]) - start / os.sysconf('SC_CLK_TCK'))
    except (OSError, IndexError, ValueError):
        pass
    # Resolve only known progress outputs. Do not read a terminal, pipe or device.
    logs = []
    for stream in ('1', '2'):
        try:
            path = (proc / 'fd' / stream).resolve()
            if path.suffix in ('.log', '.out', '.txt', '.jsonl') and path.is_file() and path not in logs:
                logs.append(path)
        except (OSError, RuntimeError):
            continue
    return args, cwd, elapsed, logs


def task_records(args, cwd, dest, plan, logs, totals, pid, since):
    paths = []
    if plan:
        paths.append(dest.parent / (plan['name'] + '.log'))
    paths.extend(logs)
    for flag in ('--log_file', '--log_path', '--log', '--metrics_file'):
        value = arg(args, (flag,))
        if value and Path(value).suffix in ('.log', '.out', '.txt', '.jsonl', '.csv', '.json'):
            paths.append(cwd / value)
    if dest:
        # A number recorded by the trainer takes priority over a config default.
        config_file = progress_file(dest / 'config.json', whole=True)
        if config_file:
            cfg = json_object(config_file[1])
            for unit, (_, keys) in COUNTERS.items():
                for name in keys:
                    if count(cfg.get(name), True):
                        totals.setdefault(unit, count(cfg[name], True))
                        break
        paths.extend(dest / name for name in (
            'status.json', 'progress.json', 'trainer_state.json', 'training_state.json',
            'progress.jsonl', 'metrics.jsonl', 'train.log', 'training.log', 'progress.log',
            'output.log', 'stdout.log', 'results.csv', 'progress.csv', 'depth_curve.jsonl'))
        paths.append(dest.parent / (dest.name + '.log'))
    else:
        # Several independent jobs can share a checkout. Only use a working
        # directory status file when it explicitly identifies this process.
        for name in ('progress.json', 'status.json', 'trainer_state.json'):
            data = progress_file(cwd / name, since, whole=True)
            if data:
                record = json_object(data[1])
                if count(record.get('trainer_pid') or record.get('pid')) == pid:
                    paths.append(cwd / name)
    candidates = []
    for order, p in enumerate(dict.fromkeys(paths)):
        data = progress_file(p, since, limit=524288 if p.suffix == '.json' else 65536, whole=p.suffix == '.json')
        if not data:
            continue
        mtime, text = data
        progress = parse_progress(p, text, totals, pid)
        if progress:
            # Prefer a real training counter over a validation batch bar. A
            # stage-specific log is authoritative over auxiliary JSON metrics.
            priority = int(bool(plan and not order))
            rank = (priority, bool(progress['total']), progress['unit'] == 'epoch', mtime, -order)
            candidates.append((rank, progress, mtime))
    if candidates:
        _, progress, stamp = max(candidates, key=lambda c: c[0])
        return progress, stamp
    return None, None


def infer_job(pid, indices, now):
    info = proc_details(pid)
    if not info:
        return None
    args, cwd, elapsed, logs = info
    script = program(args)
    # A python -m module is not a model directory. Parse only script arguments.
    if script:
        args = args[next(i for i,v in enumerate(args) if Path(v).name == script) + 1:]
    elif len(args) > 2 and args[1] == '-m':
        script, args = args[2], args[3:]
    else:
        script, args = Path(args[0]).name, args[1:]
    output = arg(args, OUTPUT_ARGS)
    dest = safe_task_path(cwd / output) if output else None
    if dest and not dest.is_dir():
        dest = None
    try:
        plan = run_plan(dest, script)
    except (OSError, TypeError, ValueError, AttributeError, KeyError, IndexError):
        plan = None
    totals = {unit: count(arg(args, flags), True) for unit, flags in TOTAL_ARGS.items()}
    totals = {k: v for k, v in totals.items() if v}
    stage = {'render.py':'render', 'evaluate.py':'metrics', 'metrics.py':'metrics'}.get(script)
    if not stage:
        stage = 'train' if totals or re.search(r'train|fit|finetune', script, re.I) else '计算'
    method = clean_label(arg(args, ('--method','--project_name','--project')), clean_label(cwd.name, 'GPU'))
    scene = clean_label(arg(args, ('--scene','--run_name','--exp_name','--experiment_name','--name','--dataset',
                                   '--source_path','--data','-s')), clean_label(dest.name if dest else script, 'PID ' + str(pid)))
    phase, stages, offset = None, [], 0
    identity = str(pid)
    if dest and (plan or arg(args, ('--local_rank',)) is not None):
        identity = str(dest)
    if plan:
        scene, stages, phase = plan['scene'], plan['stages'], plan['name']
        arm = plan['arm']
        if method.lower().startswith('physir-splat'):
            method = 'PhysIR-Splat'
        method += (' · ' + arm) if arm else ''
        identity = str(dest.parent)
        if plan['goal'] and plan['goal'] == totals.get('iteration'):
            offset = plan['offset']
        if stage == 'train' and plan['goal']:
            totals.setdefault('iteration', plan['goal'])
    since = now - elapsed - 5 if elapsed is not None else now - 120
    progress, updated = task_records(args, cwd, dest, plan, logs, totals, pid, since)
    unit = next(iter(totals), 'iteration')
    step, total, speed, loss = None, totals.get(unit), None, None
    if progress:
        step, total, unit = progress['current'], progress['total'], progress['unit']
        speed, loss = progress['speed'], progress['loss']
        if stage == '计算':
            stage = 'train'
    current, goal = step, total
    if plan and stage == 'train' and plan['goal'] == total and plan['total'] and unit == 'iteration':
        total = plan['total']
        if step is not None and step >= offset:
            current, goal = step - offset, plan['goal'] - offset
    if stage in ('render', 'metrics'):
        trained = count(arg(args, ('--iteration',)), True)
        step, total = trained, plan['total'] if plan and plan['total'] else trained
        unit, current, goal, speed, loss = 'iteration', None, None, None, None
    if step is not None and total and step > total:
        step = current = None
    percent = 100 * step / total if total and step is not None else None
    eta = (total - step) / speed if speed and percent is not None else None
    if process_owner(pid) != DETAIL_USER:
        return None
    if not plan and unit == 'epoch':
        phase = 'Epoch'
    return dict(task_id=hashlib.sha256(identity.encode('utf-8', 'replace')).hexdigest()[:20],
                owner=DETAIL_USER, pid=pid, trainer_pid=pid, gpu=str(indices[0]), gpu_indices=indices,
                method=method, scene=scene, status='running', stage=stage, phase=phase, stages=stages,
                unit=unit, iteration=current, iterations=goal, step=step, total_steps=total,
                percent=percent, loss=loss, speed=speed, eta_s=eta, elapsed_s=elapsed, age=(
                    max(0, now - updated) if updated is not None else None),
                last_saved=None, validation={}, last_line='')


def live_tasks(devices, known, now):
    # Preserve the original status.json readers and discover additional running
    # jobs through the same GPU sample. Ignore unrelated files, users and history.
    active = {}
    for device in devices:
        for p in device['processes']:
            if p['user'] == DETAIL_USER and 'C' in p['type']:
                active.setdefault(p['pid'], set()).add(device['index'])
    matched, inferred = set(), {}
    for task in known:
        task.setdefault('unit', 'iteration')
        for pid in (task.get('trainer_pid'), task.get('pid')):
            if pid in active:
                matched.add(pid)
                task['gpu_indices'] = sorted(active[pid])
                task['gpu'] = str(task['gpu_indices'][0])
    for pid in sorted(active.keys() - matched):
        cards = sorted(active[pid])
        try:
            job = infer_job(pid, cards, now)
        except (OSError, ValueError, KeyError, TypeError, IndexError, AttributeError, OverflowError, RuntimeError):
            job = None
        if not job:
            if process_owner(pid) != DETAIL_USER:
                continue
            job = dict(task_id='pid-' + str(pid), owner=DETAIL_USER, trainer_pid=pid,
                       pid=pid, gpu=str(cards[0]), gpu_indices=cards, method='GPU',
                       scene='PID ' + str(pid), status='running', stage='计算', phase=None, unit=None,
                       step=None, total_steps=None, iteration=None, iterations=None,
                       percent=None, speed=None, loss=None, eta_s=None)
        ident = job['task_id']
        if ident in inferred:
            other = inferred[ident]
            combined = sorted(set(other['gpu_indices'] + cards))
            if other['step'] is None and job['step'] is not None:
                other = inferred[ident] = job
            other['gpu_indices'], other['gpu'] = combined, str(combined[0])
        else:
            inferred[ident] = job
    result = known + list(inferred.values())
    return sorted(result, key=lambda j: (j.get('gpu_indices') or [10**6], j['scene'], j['method']))


def sample(output):
    # Without a legacy batch directory, only infer jobs from live GPU processes.
    # Do not walk the SSH account's working directory by default.
    output = Path(output) if output else None
    batch = read_json(output / 'batch_status.json') if output else {}
    planned = planned_jobs(output, batch) if output else []
    now = time.time()
    jobs = [job for job in (job_state(output, item['method'], item['scene'], now)
                           for item in planned)
            if job is not None and job['status'] == 'running']
    devices = gpu_status() or [unavailable_gpu(index) for index in range(4)]
    jobs = live_tasks(devices, jobs, now)
    running = [job for job in jobs if job['status'] == 'running']
    complete = [job for job in jobs if job['status'] == 'complete']
    failed = [job for job in jobs if job['status'] in ('failed', 'interrupted')]
    comparable = (len({job.get('unit') for job in jobs}) == 1 and
                  all(job['step'] is not None and job['total_steps'] for job in jobs))
    steps = sum(job['step'] for job in jobs) if comparable else None
    total_steps = sum(job['total_steps'] for job in jobs) if comparable else None
    status = 'waiting'
    if running:
        status = 'running'
    elif jobs and len(complete) == len(jobs):
        status = 'complete'
    elif failed:
        status = 'failed'
    elif status == 'running' and not alive(batch.get('pid')):
        status = 'interrupted'
    assignment = {}
    for job in jobs:
        for index in job.get('gpu_indices', [job['gpu']]):
            if index is not None:
                assignment.setdefault(str(index), job)
    gpus = []
    for device in devices:
        job = assignment.get(str(device['index']))
        if DETAIL_USER not in device.get('compute_users', []):
            job = None
        gpus.append(dict(device, job=None if job is None else {
            'method': job['method'], 'scene': job['scene'], 'status': job['status'],
            'stage': job['stage'], 'phase': job['phase'], 'iteration': job['iteration'],
            'iterations': job['iterations'], 'percent': job['percent'], 'loss': job['loss'],
            'speed': job['speed'], 'eta_s': job['eta_s']}))
    memory = {}
    try:
        for line in Path('/proc/meminfo').read_text().splitlines():
            key, _, value = line.partition(':')
            if key in ('MemTotal', 'MemAvailable'):
                memory[key] = int(value.split()[0]) / 1024 ** 2
    except (OSError, ValueError):
        pass
    disk_path = output or Path.home()
    while not disk_path.exists() and disk_path != disk_path.parent:
        disk_path = disk_path.parent
    return dict(
        sample_time=now, status=status, detail_user=DETAIL_USER, hostname=os.uname().nodename,
        own_compute_processes=sum(1 for g in devices for p in g['processes']
                                  if p['user'] == DETAIL_USER and 'C' in p['type']),
        gpu_available=any(g['available'] for g in devices),
        completed=len(complete), running=len(running),
        failed=len(failed), count=len(jobs), steps=steps, total_steps=total_steps,
        percent=100.0 * steps / total_steps if total_steps else None,
        jobs=jobs, gpus=gpus, memory=memory, load_1m=os.getloadavg()[0],
        disk_gib=shutil.disk_usage(disk_path).free / 1024 ** 3,
        batch=dict(status=status, gpus=sorted({job['gpu'] for job in jobs if job['gpu'] is not None}),
                   scenes=sorted({job['scene'] for job in jobs}),
                   methods=sorted({job['method'] for job in jobs})))


if __name__ == '__main__':
    target = sys.argv[1]
    interval = float(sys.argv[2])
    while True:
        started = time.monotonic()
        print(json.dumps(sample(target), ensure_ascii=False, allow_nan=False), flush=True)
        time.sleep(max(0, interval - (time.monotonic() - started)))
'''


class Collector:
    """Keeps one ssh session open and exposes the newest snapshot."""

    def __init__(self, host, output, interval):
        remote = ' '.join(shlex.quote(value) for value in
                          ['python3', '-u', '-c', COLLECTOR, output, str(interval)])
        self.command = [
            'ssh', '-T', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=8',
            '-o', 'ServerAliveInterval=10', '-o', 'ServerAliveCountMax=2',
            '-o', 'ClearAllForwardings=yes', '-o', 'ForwardAgent=no',
            '--', host, remote,
        ]
        if host == 'local':
            self.command = [sys.executable, '-u', '-c', COLLECTOR, output, str(interval)]
        self.timeout = max(25, 3 * interval)
        self.lock = threading.Lock()
        self.stop = threading.Event()
        self.snapshot = None
        self.received_at = None
        self.connected = False
        self.thread = threading.Thread(target=self.run, daemon=True)

    def read(self):
        with self.lock:
            age = None if self.received_at is None else time.monotonic() - self.received_at
            return {'connected': self.connected and age is not None and age < self.timeout,
                    'snapshot_age': age, 'data': self.snapshot}

    def run(self):
        while not self.stop.is_set():
            try:
                self.collect()
            except (OSError, ValueError) as error:
                if not self.stop.is_set():
                    print('正在重连 SSH：' + str(error), file=sys.stderr, flush=True)
            finally:
                with self.lock:
                    self.connected = False
            self.stop.wait(5)

    def collect(self, once=False):
        with subprocess.Popen(self.command, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE) as ssh:
            try:
                with selectors.DefaultSelector() as watcher:
                    watcher.register(ssh.stdout, selectors.EVENT_READ)
                    buffered = b''
                    deadline = time.monotonic() + self.timeout
                    while not self.stop.is_set():
                        if time.monotonic() >= deadline:
                            raise TimeoutError('等待服务器采样超时')
                        if not watcher.select(timeout=1):
                            continue
                        chunk = os.read(ssh.stdout.fileno(), 65536)
                        if not chunk:
                            raise ConnectionError('SSH 采样已结束，请检查上方的 SSH 输出')
                        lines = (buffered + chunk).split(b'\n')
                        buffered = lines.pop()
                        if len(buffered) > 262144:
                            raise ValueError('服务器采样超过预期大小')
                        for line in lines:
                            try:
                                snapshot = json.loads(line)
                            except ValueError:
                                continue  # the login shell may print a banner
                            if not isinstance(snapshot, dict) or 'sample_time' not in snapshot:
                                continue
                            now = time.monotonic()
                            with self.lock:
                                self.snapshot = snapshot
                                self.received_at = now
                                self.connected = True
                            deadline = now + self.timeout
                            if once:
                                return
            finally:
                if ssh.poll() is None:
                    ssh.terminate()
                    try:
                        ssh.wait(timeout=2)
                    except subprocess.TimeoutExpired:
                        ssh.kill()


PAGE = r'''<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="theme-color" content="#122631"><title>服务器 GPU 看板</title>
<style>
:root{font-family:system-ui,-apple-system,sans-serif;color:#18313d;background:#eef3f6;font-variant-numeric:tabular-nums}
*{box-sizing:border-box}body{margin:0}[hidden]{display:none!important}
header{background:#122631;color:#fff;position:sticky;top:0;z-index:2;box-shadow:0 2px 12px #12263122}
.header-inner{max-width:1100px;margin:auto;padding:14px 18px 0}.brand{font-size:15px;font-weight:700;letter-spacing:.03em}
nav{display:flex;gap:24px;margin-top:12px}nav a{color:#b4c9d4;text-decoration:none;padding:9px 0 12px;border-bottom:3px solid transparent;font-size:15px;font-weight:600}
nav a[aria-current=page]{color:#fff;border-color:#5edac5}a:focus-visible{outline:2px solid #5edac5;outline-offset:4px}
main{max-width:1100px;margin:auto;padding:24px 18px 36px}h1{font-size:27px;margin:0 0 8px}h2{font-size:17px;margin:0}
p{margin:8px 0}.muted,small{color:#536c78;font-size:13px;line-height:1.6}.connection{margin-bottom:22px}
.grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:16px}.card{background:#fff;border:1px solid #dbe5eb;border-radius:15px;padding:19px;min-width:0}
.row{display:flex;justify-content:space-between;gap:12px;align-items:center}.badge{background:#edf2f5;color:#536c78;border-radius:20px;padding:5px 9px;font-size:12px;white-space:nowrap}
.busy{background:#fff0d6;color:#8b5600}.running{background:#def5e8;color:#126141}.failed,.interrupted{background:#ffe5e2;color:#a32c28}
.gpu-name{margin-top:6px}.usage{display:flex;align-items:baseline;gap:6px;margin-top:18px}.usage strong{font-size:34px;letter-spacing:-.03em}.usage small{margin-left:auto}
progress{width:100%;height:8px;accent-color:#087e7b;margin:9px 0 14px}.stats{display:grid;grid-template-columns:1fr 1fr;gap:12px;padding-bottom:14px;border-bottom:1px solid #e9eff3}.stats span{display:block;font-size:12px;color:#536c78}.stats strong{display:block;font-size:15px;margin-top:4px}
.users{font-size:14px;line-height:1.6;margin-top:14px;font-weight:600}.scroll{overflow:auto}table{border-collapse:collapse;width:100%;font-size:13px}th,td{text-align:left;padding:10px 6px;border-bottom:1px solid #edf1f4;white-space:nowrap}th{font-weight:500;color:#536c78}.numeric{text-align:right}
.section{margin-top:18px}.empty{text-align:center;padding:42px 20px}.empty h2{font-size:19px;margin-bottom:12px}.empty p{max-width:580px;margin:8px auto}.job-title{margin:16px 0 2px;font-size:19px;font-weight:700}dl{display:grid;grid-template-columns:1fr auto;gap:10px;font-size:14px}dt{color:#536c78}dd{margin:0;text-align:right}.log{white-space:pre-wrap;overflow-wrap:anywhere;font:12px ui-monospace,monospace;background:#f2f6f8;padding:10px;border-radius:8px;max-height:100px;overflow:auto}.error{color:#a32c28}.notice{padding:10px 13px;border-radius:8px;background:#fff0d6;color:#8b5600;font-size:13px}.subhead{margin:20px 0 14px}.footer{margin-top:22px}
@media(max-width:620px){main{padding:20px 12px}.header-inner{padding-left:14px;padding-right:14px}.grid{grid-template-columns:1fr}.card{padding:16px}h1{font-size:24px}.usage strong{font-size:30px}}

.task-name{overflow-wrap:anywhere}.job-title{font-variant-numeric:tabular-nums;font-size:23px}
.task-total{display:flex;align-items:baseline;gap:6px;flex-wrap:wrap;margin:13px 0 0}
.task-total strong{font-size:25px;font-variant-numeric:tabular-nums;letter-spacing:-.03em}
.task-total span{margin-left:auto;color:#087e7b;font-weight:650}
.task-detail{border-top:1px solid #e5edef;padding-top:13px;margin-top:8px}
.task-detail summary{color:#087e7b;font-weight:600;cursor:pointer;font-size:14px}
.stage-list{display:grid;gap:10px;padding:0;margin:14px 0 0;list-style:none;font-size:14px}
.stage-list li{display:flex;align-items:center;gap:10px;overflow-wrap:anywhere}
.stage-list li.current{color:#087e7b;font-weight:650}
.stage-list small{margin-left:auto;white-space:nowrap}
.task-detail dd{font-variant-numeric:tabular-nums}.job-unit{font-weight:500;color:#536c78}
#task-cards{align-items:start}#overall[hidden]{display:none}
</style></head><body>
<header><div class="header-inner"><div class="brand">服务器 · GPU 看板</div><nav aria-label="页面导航"><a id="nav-home" href="/">显卡总览</a><a id="nav-tasks" href="/tasks">我的任务</a></nav></div></header>
<main><p id="connection" class="muted connection" role="status">正在连接服务器…</p>
<section id="home-page"><h1>显卡总览</h1><p id="gpu-summary" class="muted">等待显卡状态</p><p id="gpu-warning" class="notice" hidden></p><div id="gpus" class="grid section"></div><section class="card section"><h2>服务器状态</h2><p id="server" class="muted">—</p></section></section>
<section id="tasks-page" hidden><h1>我的任务</h1><p class="muted">按显卡列出当前账号正在运行的任务，训练进度取自实际记录。</p>
<section id="empty-tasks" class="card section empty" hidden><h2>暂无运行中的任务</h2><p id="empty-reason" class="muted"></p><p class="muted">其他用户的显卡占用与进程所属用户可在「显卡总览」查看。</p></section>
<div id="task-content" hidden><section class="card section"><div class="row"><h2>运行概览</h2><span id="state" class="badge"></span></div><progress id="overall" max="100" value="0"></progress><p id="summary"></p><small>计量单位不同时，各任务分别显示进度。</small></section><h2 class="subhead">任务列表</h2><div id="task-cards" class="grid"></div></div></section>
<p class="muted footer">自动刷新 · 只读监控</p></main>
<script>
const $=id=>document.getElementById(id),put=(id,v)=>{$(id).textContent=v};
const num=(v,n=0)=>Number.isFinite(v)?v.toLocaleString('zh-CN',{maximumFractionDigits:n}):'—';
const labels={queued:'排队',waiting:'等待',running:'运行中',complete:'已完成',failed:'失败',interrupted:'已中断',initializing:'初始化',train:'训练',render:'渲染',metrics:'指标计算',rgb:'RGB',color:'RGB',thermal:'热红外',joint:'联合'};
const label=v=>labels[v]||v||'—';
function node(tag,value,cls){const e=document.createElement(tag);if(value!==undefined)e.textContent=value;if(cls)e.className=cls;return e;}
function duration(v){if(!Number.isFinite(v))return '—';const s=Math.floor(Math.max(0,v));return [Math.floor(s/3600),Math.floor(s/60)%60,s%60].map(x=>String(x).padStart(2,'0')).join(':');}
function stage(j){return [label(j.stage),j.phase&&label(j.phase)].filter(Boolean).join(' · ');}
function route(){const tasks=location.pathname==='/tasks';$('home-page').hidden=tasks;$('tasks-page').hidden=!tasks;for(const [id,on] of [['nav-home',!tasks],['nav-tasks',tasks]]){if(on)$(id).setAttribute('aria-current','page');else $(id).removeAttribute('aria-current');}document.title=(tasks?'我的任务':'显卡总览')+' · 服务器 GPU 看板';}
for(const id of ['nav-home','nav-tasks'])$(id).addEventListener('click',e=>{if(e.button||e.ctrlKey||e.metaKey||e.shiftKey||e.altKey)return;e.preventDefault();history.pushState(null,'',$(id).getAttribute('href'));route();});window.addEventListener('popstate',route);route();
function processTable(processes,empty){const t=node('table'),head=node('thead'),h=node('tr');for(const title of ['所属用户','PID / 进程','显存 MiB'])h.append(node('th',title));head.append(h);t.append(head);const body=node('tbody');for(const p of processes){const r=node('tr');r.append(node('td',p.user||'未知 / 已退出'),node('td',p.pid+' / '+p.name),node('td',num(p.used),'numeric'));body.append(r);}if(!processes.length){const r=node('tr'),cell=node('td',empty,'muted');cell.colSpan=3;r.append(cell);body.append(r);}t.append(body);const scroll=node('div',undefined,'scroll');scroll.append(t);return scroll;}
function gpuCard(g){const c=node('section',undefined,'card'),row=node('div',undefined,'row');row.append(node('h2','GPU '+g.index),node('span',!g.available?'采样不可用':g.busy?'计算任务运行中':'无计算任务','badge '+(g.busy?'busy':'')));c.append(row,node('p',g.name||'GPU 型号暂不可用','muted gpu-name'));const usage=node('div',undefined,'usage');usage.append(node('strong',num(g.util)+'%'),node('span','利用率','muted'),node('small','显存 '+num(Number.isFinite(g.used)?g.used/1024:null,1)+' / '+num(Number.isFinite(g.total)?g.total/1024:null,1)+' GiB'));c.append(usage);const bar=node('progress');bar.max=100;bar.value=g.util||0;bar.setAttribute('aria-label','GPU '+g.index+' 利用率');c.append(bar);const stats=node('div',undefined,'stats');for(const [key,value] of [['温度',num(g.temp)+' °C'],['功耗 / 上限',num(g.power,1)+' / '+num(g.power_limit,0)+' W']]){const block=node('div');block.append(node('span',key),node('strong',value));stats.append(block);}c.append(stats);c.append(node('p',g.compute_users.length?'计算进程用户：'+g.compute_users.join('、'):g.busy?'计算进程用户：无法识别':'当前没有计算进程','users'));const compute=g.processes.filter(p=>p.type.includes('C')),graphics=g.processes.filter(p=>!p.type.includes('C'));c.append(processTable(compute,g.available?'当前没有可见计算进程':'进程信息暂不可用'));if(graphics.length){const details=node('details'),title=node('summary','系统图形进程（不代表训练任务）','muted');details.style.marginTop='12px';details.append(title,processTable(graphics,''));c.append(details);}return c;}

const unitName = j => ({epoch:'轮',iteration:'步',step:'步'})[j.unit] || '步';
function taskCard(j) {
  const c = node('section',undefined,'card'), top = node('div',undefined,'row');
  const ids = j.gpu_indices?.length ? j.gpu_indices.join('、') : (j.gpu ?? '—');
  top.append(node('h2',j.scene,'task-name'),node('span','GPU '+ids,'badge running'));
  c.append(top,node('p',j.method+' · '+stage(j),'muted'));
  const total = node('div',undefined,'task-total');
  if (j.step!=null || j.total_steps!=null) {
    total.append(node('strong',num(j.step)+' / '+num(j.total_steps)),node('small',unitName(j),'job-unit'));
    if (j.percent!=null) total.append(node('span',num(j.percent,1)+'%'));
  } else total.append(node('p','暂无可读取的训练进度','muted'));
  c.append(total);
  if (Number.isFinite(j.percent)) {
    const bar=node('progress');bar.max=100;bar.value=j.percent;
    bar.setAttribute('aria-label', j.scene+' 训练进度'); c.append(bar);
  }
  if (j.step==null && j.total_steps!=null) c.append(node('p','等待首条进度记录','muted'));
  if (j.step!=null && j.total_steps==null) c.append(node('p','训练尚未提供总数','muted'));
  if (j.age>90) c.append(node('p','进度已超过 90 秒未更新','notice'));
  const details=node('details',undefined,'task-detail'), dl=node('dl');
  details.dataset.job=j.task_id || [j.method,j.scene,j.gpu].join('-');
  const index = j.stages?.findIndex(s => s.status==='current') ?? -1;
  details.append(node('summary',index>=0 ? '任务详情 · 第 '+(index+1)+' / '+j.stages.length+' 阶段' : '任务详情'));
  function metric(k,v){if(v!=null)dl.append(node('dt',k),node('dd',v));}
  if(j.iterations && (j.iterations!==j.total_steps || j.iteration!==j.step))
    metric('本阶段',num(j.iteration)+' / '+num(j.iterations)+' '+unitName(j));
  metric('进程 PID',j.trainer_pid || j.pid);
  metric('损失',j.loss!=null ? num(j.loss,6):null);
  metric('速度',j.speed!=null ? num(j.speed,2)+' it/s':null);
  metric('本阶段已用',j.elapsed_s!=null?duration(j.elapsed_s):null);
  metric('预计训练剩余',j.eta_s!=null?duration(j.eta_s):null);
  metric('最近保存',j.last_saved!=null?num(j.last_saved):null);
  metric('进度更新时间',j.age!=null?num(j.age)+' 秒前':null);
  details.append(dl);
  if (j.stages?.length) {
    const ol=node('ol',undefined,'stage-list');
    for(const item of j.stages){
      const li=node('li',undefined,item.status);
      const name=({check_inputs:'输入检查',render:'渲染',evaluate:'评估'})[item.name]||item.name;
      li.append(node('span',name),node('small',(item.goal?num(item.goal)+' 步 · ':'')+
        ({current:'当前',previous:'已过',planned:'计划中'})[item.status]));
      ol.append(li);
    }
    details.append(ol);
  }
  for(const [m,v] of Object.entries(j.validation||{}))
    details.append(node('p',label(m)+' 验证 · PSNR '+num(v.PSNR,2)+' · SSIM '+num(v.SSIM,3)+' · LPIPS '+num(v.LPIPS,3),'muted'));
  if(j.error)details.append(node('p',j.error,'error'));
  if(j.last_line)details.append(node('div',j.last_line,'log'));
  c.append(details);return c;
}
function renderTasks(d) {
  const owner=typeof d.detail_user==='string' ? d.detail_user.trim() : '';
  put('nav-tasks',owner ? '我的任务 · '+owner : '我的任务');
  const jobs=d.jobs.filter(j=>owner && j.owner===owner && j.status==='running');
  $('empty-tasks').hidden=jobs.length>0;$('task-content').hidden=!jobs.length;
  put('empty-reason',!owner ? '采集器未返回登录账号，暂不显示任务。' :
    d.own_compute_processes ? '正在匹配计算进程与进度记录。' : '当前未检测到该账号的计算进程。');
  put('state',jobs.length+' 个任务');
  const known=jobs.filter(j=>j.step!=null && j.total_steps>0).length;
  $('overall').hidden=!Number.isFinite(d.percent);
  if (Number.isFinite(d.percent)) $('overall').value=d.percent;
  put('summary',Number.isFinite(d.percent) ?
    num(d.steps)+' / '+num(d.total_steps)+' '+unitName(jobs[0])+' · '+num(d.percent,1)+'%' :
    known+' / '+jobs.length+' 个任务提供完整进度');
  const cards=$('task-cards');
  const open=new Set([...cards.querySelectorAll('details[open]')].map(x=>x.dataset.job));
  const focus=document.activeElement?.closest('details')?.dataset.job;
  const next=jobs.map(j=>{
    const card=taskCard(j),detail=card.querySelector('details');
    detail.open=open.has(detail.dataset.job);
    return card;
  });
  cards.replaceChildren(...next);
  if(focus) [...cards.querySelectorAll('details')].find(x=>x.dataset.job===focus)?.querySelector('summary')?.focus({preventScroll:true});
}
function render(reply){const d=reply.data;if(!d){put('connection','等待首个样本 · 正在连接服务器');$('task-content').hidden=true;return;}put('connection',reply.connected?'服务器 '+(d.hostname||'在线')+' · '+new Date(Date.now()-reply.snapshot_age*1000).toLocaleTimeString('zh-CN')+' 更新':'连接中断 · 显示 '+num(reply.snapshot_age)+' 秒前的样本');const busy=d.gpus.filter(g=>g.busy).length;put('gpu-summary',d.gpus.length+' 张 GPU · '+busy+' 张有计算进程 · 每张卡按实时 PID 显示所属用户');$('gpu-warning').hidden=d.gpu_available;if(!d.gpu_available)put('gpu-warning','暂时无法读取显卡状态，当前占用情况未知。');const gs=$('gpus');gs.replaceChildren();for(const g of d.gpus)gs.append(gpuCard(g));put('server','CPU 负载 '+num(d.load_1m,2)+' · 可用内存 '+num(d.memory.MemAvailable,1)+' / '+num(d.memory.MemTotal,1)+' GiB · 监控目录所在磁盘剩余 '+num(d.disk_gib,1)+' GiB');if(reply.connected && reply.snapshot_age!=null && reply.snapshot_age<=30){renderTasks(d);}else{
  $('task-content').hidden=true;$('empty-tasks').hidden=false;
  put('empty-reason','连接中断或数据已过期，已暂停显示任务进度。');
}}
async function update(){const abort=new AbortController(),deadline=setTimeout(()=>abort.abort(),9000);try{const response=await fetch('/api/status',{cache:'no-store',signal:abort.signal});if(!response.ok)throw Error(response.status);render(await response.json());}catch(error){put('connection','看板连接暂时不可用，正在自动重试');$('task-content').hidden=true;}finally{clearTimeout(deadline);setTimeout(update,3000);}}update();
</script></body></html>
'''.encode('utf-8')

HOST_PATTERN = re.compile(
    r'(?:localhost|::1|127\.0\.0\.1|\[::1\]'
    r'|[0-9]{1,3}(?:\.[0-9]{1,3}){3}'
    r'|[a-z0-9-]+(?:\.[a-z0-9-]+)*\.ts\.net)(?::[0-9]{1,5})?')


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        host = self.headers.get('Host', '').strip().lower()
        if host and not HOST_PATTERN.fullmatch(host):
            self.respond(403, 'text/plain; charset=utf-8', b'Invalid Host')
            return
        path = self.path.split('?', 1)[0]
        if path in ('/', '/tasks'):
            self.respond(200, 'text/html; charset=utf-8', PAGE)
        elif path == '/api/status':
            body = json.dumps(self.server.collector.read(), allow_nan=False).encode('utf-8')
            self.respond(200, 'application/json; charset=utf-8', body)
        else:
            self.respond(404, 'text/plain; charset=utf-8', b'Not found')

    def respond(self, status, content_type, body):
        self.send_response(status)
        self.send_header('Content-Type', content_type)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.send_header('Referrer-Policy', 'no-referrer')
        self.send_header('Content-Security-Policy',
                         "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; "
                         "connect-src 'self'; frame-ancestors 'none'; base-uri 'none'")
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, format, *args):
        pass


def read_settings(path):
    """Optional, local-only defaults for the Mac. Never copy SSH credentials here."""
    try:
        values = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {}
    if (not isinstance(values, dict) or set(values) - {"host", "output"}
            or any(not isinstance(v, str) or "\x00" in v for v in values.values())):
        raise ValueError("配置只能包含字符串字段 host 和 output")
    return values


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--host', help='Mac 上的 SSH 别名，也可保存在 settings.local.json')
    parser.add_argument('--output', help='可选的服务器端批次输出目录')
    parser.add_argument('--port', type=int, default=DEFAULT_PORT)
    parser.add_argument('--interval', type=int, default=5, help='服务器采样间隔（秒）')
    parser.add_argument('--bind', default='127.0.0.1', help='监听地址，默认为本机回环地址')
    parser.add_argument('--local', action='store_true', help='直接在服务器上读取本地文件')
    parser.add_argument('--once', action='store_true', help='打印一次采样后退出')
    args = parser.parse_args()
    try:
        settings = read_settings(SETTINGS)
    except (OSError, ValueError) as exc:
        parser.error(f"无法读取 {SETTINGS.name}，{exc}")
    host = args.host if args.host is not None else settings.get("host", "")
    output = args.output if args.output is not None else settings.get("output", "")
    if not args.local and not host.strip():
        parser.error("请通过 --host 指定 SSH 别名，或填写 settings.local.json。")
    if not 1 <= args.port <= 65535 or args.interval < 3:
        parser.error('端口或采样间隔不合法')
    collector = Collector('local' if args.local else host, output, args.interval)
    if args.once:
        collector.collect(once=True)
        print(json.dumps(collector.snapshot, ensure_ascii=False, indent=1))
        return
    with ThreadingHTTPServer((args.bind, args.port), Handler) as server:
        server.collector = collector
        collector.thread.start()
        signal.signal(signal.SIGTERM, signal.default_int_handler)
        print('GPUBoard · http://' + args.bind + ':' + str(args.port), flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            collector.stop.set()
            collector.thread.join(timeout=4)


if __name__ == '__main__':
    main()
