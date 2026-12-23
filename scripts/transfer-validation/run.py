"""Local two-process fault and route-switch acceptance. Uses only random fixture data."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import secrets
import sys
import sqlite3
import subprocess
import tempfile
import time

BASE = Path(__file__).resolve().parents[2] / 'tmp/large-transfer'
MIB = 1024 * 1024
os.umask(0o077)


def digest(path):
    sha = hashlib.sha256()
    with path.open('rb') as f:
        for block in iter(lambda: f.read(MIB), b''):
            sha.update(block)
    return sha.hexdigest()


def wait_line(path, prefix, process, seconds):
    end = time.monotonic() + seconds
    with path.open() as f:
        while time.monotonic() < end:
            line = f.readline()
            if line.startswith(prefix):
                return line.strip()
            if not line:
                if process.poll() is not None:
                    break
                time.sleep(.05)
    raise RuntimeError(f'missing {prefix} in {path}')


def start(root, role, log, **settings):
    folder = root / ('hl-probe-' + role)
    folder.mkdir(exist_ok=True)
    (folder / 'fixture').touch()
    (folder / 'inbox').mkdir(exist_ok=True)
    env = {k: v for k, v in os.environ.items() if not k.startswith(('HAPPY_', 'HL_'))}
    env.update(HAPPY_LAUNCHER_DATA_DIR=str(folder), NSUnbufferedIO='YES')
    env.update({'HL_' + k: str(v) for k, v in settings.items()})
    with log.open('xb') as output:
        return subprocess.Popen([root / 'probe'], env=env, stdout=output, stderr=subprocess.STDOUT)


def run(root, resources):
    if not __debug__:
        raise RuntimeError('Python assertions must be enabled')
    parser = argparse.ArgumentParser()
    parser.add_argument('mode', choices=['large', 'switch', 'publish', 'quick', 'config', 'live', 'renew', 'expiry', 'renew-large', 'pause', 'cancel'])
    parser.add_argument('--relay', type=Path)
    parser.add_argument('--renew-seconds', type=float, default=8)
    parser.add_argument('--mib', type=int, choices=range(17, 257), default=32, metavar='17..256')
    args = parser.parse_args()
    if not 0 < args.renew_seconds <= 1740:
        parser.error('--renew-seconds must be positive and at most 1740')
    print(root)
    stopping = args.mode in ('pause', 'cancel')
    if stopping or args.mode in ('expiry', 'renew-large'):
        # Do not touch the deployed server. Drive its production timeout path on loopback.
        token = secrets.token_hex(32)
        server = subprocess.Popen([sys.executable, BASE.parents[1] / 'relay/server.py',
                                   '--host', '127.0.0.1', '--port', '0', '--local-test',
                                   '--test-session-seconds', '1.25' if args.mode == 'expiry' else '60'],
                                  env=dict(os.environ, HAPPY_RELAY_TOKEN=token), stdout=subprocess.PIPE, text=True)
        resources.append(server)
        port = int(server.stdout.readline().split('port ')[1].split(';')[0])
        args.relay = root / 'local-relay.json'
        args.relay.write_text(json.dumps(dict(url=f'tcp://127.0.0.1:{port}', token=token, fingerprint='')))
    shutil.copy2(BASE / "probe", root / "probe")
    roles = ['receive', 'send']
    identities = {}
    for role in roles:
        log = root / (role + '.log')
        p = start(root, role, log)
        assert p.wait(timeout=45) == 0, log
        identities[role] = wait_line(log, 'IDENTITY ', p, 1).split()[1]
    source = root / 'hl-probe-send/source.bin'
    config = args.mode == 'config'
    if config:
        stages = [('crash', 600000), ('complete', 0), ('', 0)]
    elif args.mode in ('large', 'renew-large'):
        with source.open('xb') as out:
            for _ in range(10240):
                out.write(os.urandom(MIB))
        assert source.stat().st_size == 10240*MIB
        if args.mode == 'renew-large':
            stages = [('', 0)]
        else:
            stages = [('sleep', 32*MIB), ('crash', 4096*MIB+131072), ('published', 0), ('', 0)]
    else:
        source.write_bytes(os.urandom(args.mib*MIB + 57))
        stages = {
            'expiry': [('expiry', 2*MIB)],
            'live': [('live', 4*MIB)],
            'switch': [('switch', 4*MIB), ('crash', 16*MIB), ('', 0)],
            'publish': [('published', 0), ('', 0)],
            'quick': [('crash', MIB+131072), ('complete', 0), ('', 0)]
        }.get(args.mode, [('', 0)])
    sha = '' if config else digest(source)
    size = None if config else source.stat().st_size
    if not config:
        print('SOURCE', size, sha)
    total, stored, blocks = 0, 0, 0
    started = time.monotonic()
    for idx, (fault, cut) in enumerate(stages):
        recv, send = [root / f'{idx}-{r}.log' for r in roles]
        options = {}
        if config:
            options['CONFIG'] = 1
        if args.mode == 'live':
            options['LIVE'] = 1
        if args.mode in ('renew', 'expiry', 'renew-large'):
            options['RENEW'] = {'renew': args.renew_seconds, 'renew-large': 58, 'expiry': 1740}[args.mode]
        if stopping:
            options.update(ACTION=args.mode, RENEW=0.05)
        if (stopping or args.mode in ('switch', 'live', 'renew', 'expiry', 'renew-large') or (config and args.relay)) and idx != 1:
            if not args.relay:
                raise ValueError('--relay required')
            options['RELAY'] = args.relay.resolve()
        print('BEGIN', idx, 'relay' if 'RELAY' in options else 'local', time.strftime('%H:%M:%S'))
        a = start(root, 'receive', recv, ROLE='receive', PEER=identities['send'],
                  SHA256=sha, FAULT=fault, CUT=cut, **options)
        processes = [a]
        try:
            port = wait_line(recv, 'LISTEN ', a, 30).split()[1]
            b = start(root, 'send', send, ROLE='send', PEER=identities['receive'], PORT=port, **options)
            processes.append(b)
            if fault == 'sleep':
                print(wait_line(recv, 'FAULT sleep', a, 180))
                time.sleep(36)
                a.send_signal(signal.SIGCONT)
            status = [p.wait(timeout=1800) for p in processes]
        finally:
            for proc in processes:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
        print('STAGE', idx, fault or 'finish', status, round(time.monotonic()-started, 2))
        for line in send.read_text().splitlines():
            if line.startswith('SNAPSHOT '):
                _, n, h = line.split()
                if size is None:
                    size, sha = int(n), h
                    print('SOURCE', size, sha)
                assert (int(n), h) == (size, sha)
            if line.startswith('CHUNK '):
                offset, count = map(int, line.split()[1:])
                assert offset == total and 0 < count <= 131072, (offset, total, count)
                total += count
                blocks += 1
        for line in recv.read_text().splitlines():
            if line.startswith('STORED '):
                pos = int(line.split()[1])
                assert stored < pos <= stored + 131072, (stored, pos)
                stored = pos
        print('SENT', total, 'STORED', stored, 'BLOCKS', blocks)
        assert total == stored
        if stopping:
            assert status == [0, 0] and 0 < total < size
            assert recv.read_text().count('CONSENT ') == 1
            for log in (send, recv):
                assert f'STOPPED {args.mode} {total}' in log.read_text()
                assert log.read_text().count('SESSION ') >= 2
            inbox = root / 'hl-probe-receive/inbox'
            children = list(inbox.iterdir())
            if args.mode == 'pause':
                assert len(children) == 1 and children[0].name.endswith('.partial')
                part = children[0] / 'source.bin'
                assert part.stat().st_size == total
                part.unlink()
                children[0].rmdir()
            else:
                assert not children
            source.unlink()
            print('PASS STOP', args.mode, total)
            return
        if args.mode in ('renew', 'expiry', 'renew-large'):
            assert status == [0, 0], (recv, send)
            accepts = [int(line.split()[1]) for line in recv.read_text().splitlines() if line.startswith('ACCEPT ')]
            print('OFFSETS', accepts)
            assert len(accepts) >= (2 if args.mode == 'expiry' else 3)
            assert accepts == sorted(set(accepts)) and accepts[0] == 0
            if args.mode == 'expiry':
                assert accepts == [0, cut, 8*MIB, 16*MIB]
            assert recv.read_text().count('CONSENT ') == 1
            for log in (send, recv):
                sessions = [line.split() for line in log.read_text().splitlines() if line.startswith('SESSION ')]
                assert len(sessions) >= len(accepts) and len({row[1] for row in sessions}) == 1
        elif fault == 'live':
            assert status == [0, 0]
            for log in (send, recv):
                lines = log.read_text().splitlines()
                pid = next(line.split()[-1] for line in lines if line.startswith('LISTEN '))
                assert f'REROUTE direct {pid}' in lines
            assert f'FAULT live {cut}' in recv.read_text()
        elif fault:
            expected = 77 if fault in ('crash','complete','published') else 78
            assert status == [expected,78], (recv, send)
            assert stored == (cut or size)
        else:
            assert status == [0,0]
    assert total == size
    if config:
        assert f'PENDING {size} {sha}' in recv.read_text()
        assert f'CONFIRMED {size}' in send.read_text()
        print('PASS CONFIG BYTES', total, 'BLOCKS', blocks, 'SHA256', sha)
        return
    inbox = root / 'hl-probe-receive/inbox'
    children = list(inbox.iterdir())
    assert len(children) == 1 and not children[0].name.startswith('.')
    path = children[0] / 'source.bin'
    assert list(children[0].iterdir()) == [path] and digest(path) == sha
    ids = set()
    for role in roles:
        db = root / ('hl-probe-' + role) / 'workspace.sqlite'
        with sqlite3.connect(db.as_uri() + '?mode=ro', uri=True) as connection:
            payload = json.loads(connection.execute('SELECT payload FROM workspace_snapshot WHERE id=1').fetchone()[0])
        records = payload['transferHistory']
        assert len(records) == 1 and records[0]['state'] == '完成' and records[0]['completedBytes'] == total
        ids.add(records[0]['id'])
    assert len(ids) == 1
    print('PASS', ids.pop(), 'BYTES', total, 'BLOCKS', blocks, 'SHA256', sha, 'SECONDS', round(time.monotonic()-started, 2))
    for data in [source, path]:
        data.unlink()


if __name__ == '__main__':
    folder = Path(tempfile.mkdtemp(dir=BASE, prefix='run-'))
    resources = []
    try:
        run(folder, resources)
    finally:
        for proc in resources:
            proc.terminate()
            proc.wait(timeout=5)
        (folder / 'local-relay.json').unlink(missing_ok=True)
        for role in ['send', 'receive']:
            (folder / ('hl-probe-' + role) / 'identity.json').unlink(missing_ok=True)
        (folder / 'probe').unlink(missing_ok=True)
