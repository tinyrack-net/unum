# /// script
# requires-python = ">=3.11"
# dependencies = ["websockets>=15,<17", "httpx>=0.27"]
# ///
"""Loopback env-hub contract fixture. No shell, filesystem or MCP backend."""
import argparse
import base64
import json
import os
import re
import sys
import threading
from uuid import UUID

HOME = '/workspace'
NAME = 'test-linux'
REJECTED = 'mock envd: unsupported operation or arguments'
# Exact UI fixture literals, not a language. Never parse or execute incoming text.
SEED = ('mkdir -p /workspace/site/src /workspace/Workspaces/tinyrack/design '
        '/workspace/Workspaces/personal/design-system /workspace/.cache/design-hidden '
        '/workspace/Documents /workspace/Downloads /workspace/Projects /workspace/backups '
        "/workspace/bin && printf 'Use British spelling.\\n' > /workspace/site/AGENTS.md")
OS_RELEASE = b'NAME="Unum mock Linux"\nID=unum-fixture\n'
HELLO = dict(type='hello', protocol_version=1, env_name=NAME, envd_version='mock', os='linux', hostname='mock-envd',
             home=HOME, create_dir=True, search_dirs=True, read_bytes=True, write_bytes=False)


def natural(value):
    return type(value) is int and 0 <= value <= 2**64 - 1


class Workspace:
    def __init__(self):
        self.dirs = {HOME}
        self.files = {'/etc/os-release': OS_RELEASE}

    def execute(self, op):
        if (op.keys() - {'op', 'cmd', 'cwd', 'env', 'stdin', 'timeout_sec'} or
                op.get('cwd') is not None or op.get('stdin') is not None or
                op.get('env', []) != [] or op.get('timeout_sec') is not None):
            raise ValueError
        if op['cmd'] == SEED:
            self.dirs.update(HOME + '/' + name for name in (
                'site', 'site/src', 'Workspaces', 'Workspaces/tinyrack', 'Workspaces/tinyrack/design',
                'Workspaces/personal', 'Workspaces/personal/design-system', '.cache', '.cache/design-hidden',
                'Documents', 'Downloads', 'Projects', 'backups', 'bin'))
            self.files[HOME + '/site/AGENTS.md'] = b'Use British spelling.\n'
            stdout = ''
        elif op['cmd'] == 'uname -a':
            stdout = 'Linux mock-envd fixture\n'
        else:
            raise ValueError
        return dict(kind='exec', exit_code=0, stdout=stdout, stderr='', truncated=False,
                    timed_out=False, duration_ms=0)

    def listing(self, path, page):
        if path not in self.dirs:
            raise ValueError
        names = sorted((p.rsplit('/', 1)[1] for p in self.dirs if p.rsplit('/', 1)[0] == path),
                       key=str.lower)
        if page is None:
            entries = [dict(name=n, is_dir=True, size=0) for n in names]
            entries.extend(dict(name=p.rsplit('/', 1)[1], is_dir=False, size=len(data))
                           for p, data in self.files.items() if p.rsplit('/', 1)[0] == path)
            return dict(kind='dir', entries=entries)
        if not isinstance(page, dict) or page.keys() != {'offset', 'limit', 'hidden'}:
            raise ValueError
        offset, limit = page['offset'], page['limit']
        if not natural(offset) or not natural(limit) or type(page['hidden']) is not bool:
            raise ValueError
        if not page['hidden']:
            names = [n for n in names if not n.startswith('.')]
        return dict(kind='folders', names=names[offset:offset + min(128, max(1, limit))], total=len(names))

    def dispatch(self, op):
        if not isinstance(op, dict):
            raise ValueError
        kind = op['op']
        if kind == 'exec':
            return self.execute(op)
        if op == {'op': 'home'}:
            return dict(kind='home', path=HOME)
        if kind == 'search_dirs' and not op.keys() - {'op', 'root', 'query', 'hidden', 'cursor'}:
            query, hidden = op['query'], op['hidden']
            if (op['root'] != HOME or op.get('cursor') is not None or type(hidden) is not bool or
                    not isinstance(query, str) or not query.strip() or len(query.encode()) > 4096):
                raise ValueError
            paths = []
            for p in sorted(self.dirs - {HOME}):
                candidate = p[len(HOME)+1:] if '/' in query else p.rsplit('/', 1)[1]
                if (hidden or '/.' not in p) and query.lower() in candidate.lower():
                    paths.append(p)
            return dict(kind='search', paths=paths, cursor=None, truncated=False)
        path = op['path']
        fields = op.keys() - {'op', 'path'}
        if kind == 'list_dir' and fields <= {'page'}:
            return self.listing(path, op.get('page'))
        if kind == 'read_file' and fields <= {'max_bytes'}:
            data = self.files[path]
            limit = op.get('max_bytes')
            if limit is not None and not natural(limit):
                raise ValueError
            return dict(kind='file', content=data[:limit].decode(), truncated=data != data[:limit])
        if not fields:
            if kind == 'read_bytes':
                return dict(kind='bytes', data=base64.b64encode(self.files[path]).decode())
            if kind == 'stat' and (path in self.dirs or path in self.files):
                return dict(kind='stat', name=path, is_dir=path in self.dirs, size=len(self.files.get(path, b'')))
            if kind == 'create_dir' and path == HOME + '/new-site' and path not in self.dirs:
                self.dirs.add(path)
                return dict(kind='done')
        raise ValueError

    def response(self, frame):
        if (not isinstance(frame, dict) or frame.keys() != {'type', 'id', 'op'} or
                frame['type'] != 'request' or not isinstance(frame['id'], str) or
                str(UUID(frame['id'])) != frame['id']):
            raise ValueError('Invalid hub frame')
        try:
            result = dict(status='ok', value=self.dispatch(frame['op']))
        except (ValueError, TypeError, KeyError):
            result = dict(status='err', message=REJECTED)
        return dict(type='response', id=frame['id'], result=result)


def native_base():
    base = os.environ.get('BASE', '')
    match = re.fullmatch(r'http://127\.0\.0\.1:([1-9][0-9]{0,4})', base)
    if os.environ.get('UNUM_TEST_TRANSPORT') != 'native' or not match or int(match[1]) > 65535:
        raise ValueError('Expected isolated native loopback server')
    return base


def socket(base, route, token):
    from websockets.sync.client import connect
    return connect('ws' + base[4:] + route, additional_headers={'Authorization': 'Bearer ' + token},
                   proxy=None, open_timeout=5, close_timeout=1)


def serve(base, pairing):
    workspace = Workspace()
    with socket(base, '/envd/connect?name=' + NAME, pairing) as ws:
        ws.send(json.dumps(HELLO))
        for message in ws:
            ws.send(json.dumps(workspace.response(json.loads(message))))


def turn(base, token, script, project=None):
    with socket(base, '/ws', token) as ws:
        ws.send(json.dumps(dict(type='open', id=None, project=project)))
        events = []
        while True:
            event = json.loads(ws.recv(timeout=10))
            kind = event['type']
            if kind == 'opened':
                ws.send(json.dumps(dict(type='user_message', text=script)))
            elif kind in ('request', 'error'):
                raise RuntimeError('Unexpected chat event: ' + kind)
            elif kind == 'turn_done':
                return events
            else:
                events.append(event)


def contract(base):
    import httpx
    port = os.environ['MOCK_LLM_PORT']
    if not re.fullmatch('[1-9][0-9]{0,4}', port) or int(port) > 65535:
        raise ValueError('Invalid mock LLM port')
    endpoint = f'http://127.0.0.1:{port}/v1'
    with httpx.Client(base_url=base, trust_env=False) as client:
        status = client.get('/api/status').raise_for_status().json()
        if status['configured'] or status['llm_defaults']['base_url'] != endpoint:
            raise ValueError('Expected fresh core with the local mock LLM')
        checked = client.post('/api/llm/connections/check', json=dict(
            setup=dict(setup_code='DEV-SETUP'), connection=dict(kind='server'))).raise_for_status().json()
        connection = dict(draft_id=checked['draft_id'], default_model='mock-model')
        setup = dict(email='admin@localhost.invalid', setup_code='DEV-SETUP', password='00000000',
                     device_name='mock-envd', connection=connection, permission_mode='auto')
        token = client.post('/api/setup', json=setup).raise_for_status().json()['token']
        client.headers['Authorization'] = 'Bearer ' + token
        from ui import env_fixture
        env = '/api/envs/' + env_fixture.pair(base, token)
        assert client.get(env + '/home').raise_for_status().json() == HOME
        assert client.get(env + '/dir', params={'path': '/etc'}).status_code == 400
        for cmd, expected in [('uname -a', 'Linux mock-envd'), ('uname -a; unknown', REJECTED),
                              (SEED, 'exit code 0')]:
            args = json.dumps(dict(env=NAME, cmd=cmd))
            events = turn(base, token, f'@call env_exec {args} @say done')
            result, = [e for e in events if e['type'] == 'tool_result']
            assert result['ok'] == (expected != REJECTED) and expected in result['output']
        page = client.get(env + '/dir', params=dict(path=HOME, limit=128)).raise_for_status().json()
        assert 'site' in page['names'] and '.cache' not in page['names']
        for hidden in (False, True):
            params = dict(query='design', hidden=hidden)
            paths = client.get(env + '/search-dirs', params=params).raise_for_status().json()['paths']
            assert HOME + '/Workspaces/tinyrack/design' in paths
            assert (HOME + '/.cache/design-hidden' in paths) == hidden
        new = dict(name='new-site', path=HOME, env=NAME, create_folder=True)
        assert client.post('/api/projects', json=new).raise_for_status().json()['path'] == HOME + '/new-site'
        assert client.post('/api/projects', json=new).status_code == 400
        existing = dict(name='site', path=HOME + '/site', env=NAME)
        site = client.post('/api/projects', json=existing).raise_for_status().json()
        events = turn(base, token, 'Read the rules @say {{project}}', site['id'])
        assert 'Use British spelling.' in ''.join(e['text'] for e in events if e['type'] == 'assistant_delta')
        args = json.dumps(dict(files=[dict(env=NAME, path='/etc/os-release', name='system.txt')]))
        events = turn(base, token, f'@call file_send {args} @say done')
        cid = next(e['conversation']['id'] for e in events if e['type'] == 'created')
        transfers = client.get('/api/files').raise_for_status().json()['transfers']
        sent, = [t['file'] for t in transfers if t['received'] and t['conversation'] == cid]
        assert client.get('/api/attachments/' + sent['id']).raise_for_status().content == OS_RELEASE
        for enabled in (False, True):
            updated = client.put(env + '/enabled', json=dict(enabled=enabled)).raise_for_status().json()
            assert updated['enabled'] == enabled
        client.delete(env).raise_for_status()
        assert client.get('/api/envs').raise_for_status().json() == []
    print('ok: mock envd pairing, exact fixture literals, rejection, folders, project context, bytes, enable/unlink (no shell)')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--contract', action='store_true')
    mode.add_argument('--serve', action='store_true')
    if parser.parse_args().contract:
        if not __debug__:
            parser.error('Contract checks require assertions')
        contract(native_base())
    else:
        # A private stdin pipe carries the pairing credential once and binds
        # process lifetime to the UI runner, even when the runner is killed.
        from websockets.exceptions import ConnectionClosed
        base = native_base()
        secret = json.loads(sys.stdin.buffer.readline())

        # Keep the WebSocket on the main thread so errors fail the process
        # and unlink/EOF cannot race interpreter teardown on stderr.
        workspace = Workspace()
        with socket(base, '/envd/connect?name=' + NAME, secret) as ws:
            ws.send(json.dumps(HELLO))
            def monitor():
                if not os.read(sys.stdin.fileno(), 1):
                    ws.close()
            threading.Thread(target=monitor, daemon=True).start()
            try:
                for message in ws:
                    ws.send(json.dumps(workspace.response(json.loads(message))))
            except ConnectionClosed:
                # Unlink closes the transport without a close frame.
                pass
