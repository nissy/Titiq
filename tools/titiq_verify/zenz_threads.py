# Copyright 2026 Titiq contributors.
# SPDX-License-Identifier: BSD-3-Clause
"""Run under zenz_timing.zsh's checker lock. Only synthetic checker inputs."""
import hashlib
import json
import math
import os
from pathlib import Path
import re
import socket
import struct
import subprocess
import sys
import time

# Alternate unrelated readings, a one-token suffix and exact reuse.
CASES = {
    'screen': [('カタガイタイ', '肩が痛い', 'katagaitai'),
               ('キョウハイイテンキデスネ', '今日はいい天気ですね', 'kyouhaiitenkidesune'),
               # The actual session types んい for んに. This exercises a
               # spelling correction; the isolated scoring probe uses に.
               ('アシタハトモダチトトショカンニイキマス', '明日は友達と図書館に行きます', 'ashitahatomodachitotosyokanniikimasu')],
    'confirm': [('カタガコル', '肩がこる', 'katagakoru'),
                ('デンシャニノリマシタ', '電車に乗りました', 'densyaninorimasita'),
                ('キョウハテンキガイイノデサンポニイキマス', '今日は天気がいいので散歩に行きます', 'kyouhatenkigaiinodesanponiikimasu')],
}


def stats(line, device, config):
    data = dict(re.findall(r'(\w+)=(\w+)', line))
    actual = ''.join(data[k] for k in ('single', 'batch', 'scoring'))
    if actual != config or data['device'] != device or data['fallback'] != '0':
        raise RuntimeError(f'unexpected route: {line}')
    rows = int(data['rows'])
    parts = min(int(config[2]), max(1, rows // 4)) if rows else 0
    if int(data['parts']) != parts:
        raise RuntimeError(data)
    data['new'] = (int(data['prompt_tokens']) + int(data['target_tokens'])
                   - int(data['reused']))
    return data


def probe(path, generation, reading, text):
    # Packed v3 checker protocol (src/zenz/zenz_wire_protocol.h).
    prompt = ('\uee00' + reading + '\uee01').encode()
    target = text.encode()
    magic = 0x315A4E5A
    request = struct.pack('=IHH5I', magic, 3, 1, generation, 2000, 256,
                          len(prompt), len(target)) + prompt + target
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(3)
        sock.connect(str(path))
        sock.sendall(request)
        with sock.makefile('rb') as stream:
            header = struct.unpack('=IHH6I', stream.read(32))
            if header[:5] != (magic, 3, 2, generation, 0) or header[6]:
                raise RuntimeError(header)
            debug = stream.read(header[7]).decode()
            if not header[8] or len(stream.read(header[8])) != header[8]:
                raise RuntimeError('missing token info')
            return debug


def run(session, scorer, path, folder, device, config, cycles, cases):
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(('TITIQ_VERIFY_ZENZ_', 'TITIQ_ZENZ_VERIFY_'))}
    env.update(TITIQ_VERIFY_ZENZ_SLOT='8', TITIQ_VERIFY_ZENZ_SCORER=str(scorer))
    key = 'CPU' if device == 'cpu' else 'METAL'
    child = dict(env, TITIQ_ZENZ_VERIFY_GPU=str(int(device == 'gpu')))
    child[f'TITIQ_ZENZ_VERIFY_{key}_THREADS'] = config
    folder.mkdir()
    if path.exists():
        raise RuntimeError('checker slot 8 already occupied')
    samples = []
    with (folder / 'log').open('w') as log:
        worker = subprocess.Popen([scorer], env=child, stderr=log)
        try:
            for _ in range(300):
                if worker.poll() is not None:
                    raise RuntimeError('scorer exited')
                if path.is_socket():
                    break
                time.sleep(.1)
            if not path.is_socket() or worker.poll() is not None:
                raise RuntimeError('scorer unavailable')
            def resources():
                return subprocess.check_output(
                    ['ps', '-p', str(worker.pid), '-o', 'time=,rss='], text=True).strip()
            before = resources()
            generation = 0
            with (folder / 'samples.jsonl').open('w') as out:
                for cycle in range(cycles + 1):
                    for index, (reading, text, _) in enumerate(cases):
                        for kind, suffix in [('batch', ''), ('single', '。'), ('hit', '。')]:
                            generation += 1
                            data = stats(probe(path, generation, reading, text + suffix),
                                         device, config)
                            observed = ['hit', 'single', 'batch'][min(2, data['new'])]
                            if kind != observed:
                                raise RuntimeError(data)
                            data.update(cycle=cycle, case=index, kind=kind)
                            print(json.dumps(data), file=out)
                            if cycle:
                                samples.append(data)
            (folder / 'cpu-rss.txt').write_text(before + '\n' + resources() + '\n')
            # Session-level controls. Separate empty profiles, no overlap.
            for mode in ('space', 'live'):
                profile = folder / mode
                profile.mkdir()
                trace = folder / (mode + '.trace')
                commands = ['SET_CONFIG\tuse_live_conversion\t' + str(mode == 'live').lower(),
                            'SET_CONFIG\tuse_zenz_live_correction\ttrue',
                            'DEFER_ZENZ_CALLBACKS', 'SEND_KEY\tON']
                for _, _, roman in cases:
                    commands += ['RESET_CONTEXT', 'SEND_KEYS\t' + roman]
                    if mode == 'space':
                        commands += ['SEND_KEY\tSpace']
                    commands += ['WAIT_ZENZ\t2', 'SHOW', 'SEND_KEY\tEnter', 'SHOW_RESULT']
                with (folder / (mode + '.txt')).open('w') as output:
                    subprocess.run([session, '--test', '--dictionary=oss', '--profile=' + str(profile)],
                                   input='\n'.join(commands) + '\n', text=True,
                                   stdout=output, stderr=log, check=True, timeout=30,
                                   env=dict(env, TITIQ_VERIFY_ZENZ_TRACE=str(trace)))
                lines = trace.read_text().splitlines()
                replies = [stats(line, device, config) for line in lines if 'scorer verify ' in line]
                print(folder.name, mode, 'requests', sum(' submit generation=' in x for x in lines),
                      'answers', len(replies), 'done', len(completed(lines)))
            if worker.poll() is not None:
                raise RuntimeError('scorer lost')
        finally:
            if worker.poll() is None:
                worker.terminate()
            worker.wait(timeout=10)
    for kind in ('single', 'batch', 'hit'):
        times = sorted(int(x['decode_us']) for x in samples if x['kind'] == kind)
        print(folder.name, kind, len(times), 'p50/p95 us',
              times[(len(times)-1)//2], times[math.ceil(len(times)*.95)-1], flush=True)


def completed(lines):
    """One pending request at a time. A done can lead to more focus work."""
    durations = []
    seen = set()
    current = None
    state = 'idle'
    for line in lines:
        if re.search(r'async no result|timeout=true|held too long|focus timeout|context_review (timeout|aborted)', line):
            return []
        if '[key]' in line:
            if state == 'done':
                durations.append(end - start)
                current, state = None, 'idle'
            elif state != 'idle':
                return []
            continue
        if 'scorer verify ' in line:
            if state != 'response':
                return []
            state = 'scored'
            continue
        match = re.search(r'\[zenz\] (verify submit|focus submit|async response|verify done) .*?generation=(\d+)', line)
        if not match:
            continue
        event, generation = match.groups()
        if state == 'idle':
            if event != 'verify submit' or generation in seen:
                return []
            seen.add(generation)
            current = generation
            start = int(line.split()[0])
        if generation != current:
            return []
        if event == 'verify submit' and state in ('idle', 'scored'):
            state = 'pending'
        elif event == 'focus submit' and state == 'done':
            state = 'pending'
        elif event == 'async response' and state == 'pending' and 'ok=true timeout=false' in line:
            state = 'response'
        elif event == 'verify done' and state == 'scored':
            # ZenzVerifyFixer::Stop, kPassed through kScoreWorse.
            if not re.search(r'\bstop=[1-6]\b', line):
                return []
            end = int(line.split()[0])
            state = 'done'
        else:
            return []
    return durations if state == 'idle' else []


def compare_controls(folders, case_count):
    """Fail closed on incomplete checks. Keep timings for diagnosis only."""
    issues = []
    for mode in ('live', 'space'):
        reference = None
        for folder in folders:
            trace = (folder / (mode + '.trace')).read_text()
            output = (folder / (mode + '.txt')).read_text().splitlines()
            # Protobuf debug prefixes and generated undo ids vary by process.
            result = [x.rstrip() for x in output
                      if not x.startswith(('goo.gle/', 'undo_id:'))]
            if (len(completed(trace.splitlines())) != case_count or
                    sum(x.startswith('value:') for x in result) != case_count):
                issues.append(f'{folder.name} {mode}: incomplete correction')
            if reference is None:
                reference = result
            elif reference != result:
                issues.append(f'{folder.name} {mode}: output differs')
    return issues


def main():
    session, scorer, temp, count, suite, *configs = sys.argv[1:]
    if not configs or not 1 <= int(count) <= 1000:
        raise ValueError('expected 1..1000 cycles and at least one setting')
    for binary in (session, scorer):
        if b'TITIQ_VERIFY_ZENZ_SLOT' not in Path(binary).read_bytes():
            raise ValueError('checker binaries only')
    model = Path(scorer).parent / 'models/zenz-v3.2-small-Q5_K_M.gguf'
    lock = Path(__file__).resolve().parents[2] / 'src/zenz_runtime/llama_runtime.lock.json'
    if hashlib.sha256(model.read_bytes()).hexdigest().upper() != json.loads(
            lock.read_text())['model']['sha256']:
        raise ValueError('model mismatch')
    (model.parent.parent / 'run.json').write_text(json.dumps(sys.argv))
    folders = []
    for index, spec in enumerate(configs):
        if not re.fullmatch('(cpu|gpu):[1-9][1-9][1-4]', spec):
            raise ValueError(spec)
        device, config = spec.split(':')
        folder = Path(scorer).parent / f'{index:02}-{device}-{config}'
        folders.append(folder)
        run(session, scorer, Path(temp) / 'titiq-verify-zenz-8/scorer.sock',
            folder, device, config, int(count), CASES[suite])
    issues = compare_controls(folders, len(CASES[suite]))
    if issues:
        raise SystemExit('Diagnostic timings only:\\n' + '\\n'.join(issues))


if __name__ == '__main__':
    main()
