# /// script
# dependencies = ["websockets>=14", "argon2-cffi", "psycopg[binary]>=3.2"]
# ///
"""Isolated multi-user regression. Linux: UNUM_TEST_PG_ROOT=/path/to/pg18/usr uv run scripts/test_accounts.py."""
import contextlib
import hashlib
import json
import os
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from uuid import uuid4

from pg_migrations import migrate

ROOT = Path(__file__).resolve().parents[1]
SERVER = ROOT / (os.getenv('CARGO_TARGET_DIR') or 'target') / 'debug' / (
    'unum-server.exe' if os.name == 'nt' else 'unum-server')


@contextlib.contextmanager
def child(command, **kwargs):
    with subprocess.Popen(command, cwd=ROOT, **kwargs) as process:
        try:
            yield process
        finally:
            process.terminate()
            process.wait(10)


@contextlib.contextmanager
def private_database():
    # Never pick up deployment URLs. Each scenario owns a fresh private cluster.
    sys.path.insert(0, str(ROOT / 'tools/pg-capsule-fixture'))
    try:
        from pg_cluster import cluster, database_url
    finally:
        sys.path.pop(0)
    root = Path(os.environ['UNUM_TEST_PG_ROOT']).resolve(strict=True)
    base = Path(tempfile.mkdtemp(prefix='unum-accounts-', dir='/tmp'))
    print('Retaining private fixture:', base, flush=True)
    env = dict(PATH='/usr/bin:/bin', HOME=str(base), TMPDIR=str(base), LANG='C.UTF-8')
    with cluster(base, root, env) as directory:
        key = base / 'vault.key'
        key.write_bytes(secrets.token_bytes(32))
        key.chmod(0o400)
        yield base / 'data', dict(VAULT_KEY_FILE=str(key), DATABASE_URL=database_url(directory))


@contextlib.contextmanager
def server(data, code, **settings):
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        address = '127.0.0.1:%d' % sock.getsockname()[1]
    cmd = [SERVER, '--listen', address, '--data-dir', data]
    env = {key: os.environ[key] for key in ('PATH', 'SYSTEMROOT', 'TEMP', 'TMP', 'TMPDIR') if key in os.environ}
    with child(cmd, env=dict(env, CORE_SETUP_CODE=code, **settings), stdout=subprocess.DEVNULL) as proc:
        for _ in range(200):
            assert proc.poll() is None, 'server exited'
            try:
                with urllib.request.urlopen('http://' + address + '/healthz', timeout=1):
                    break
            except OSError:
                time.sleep(.05)
        else:
            raise TimeoutError('server not ready')
        yield address, proc.pid


def client(addr):
    def api(path, token=None, body=None, *, method=None, status=200):
        headers = {'Content-Type': 'application/json'}
        if token:
            headers['Authorization'] = 'Bearer ' + token
        req = urllib.request.Request('http://' + addr + '/api/' + path,
                                     data=body if isinstance(body, bytes) else (
                                         json.dumps(body).encode() if body is not None else None),
                                     headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=15) as response:
                assert response.status == status, (path, response.status, status)
                if status != 204:
                    if path.startswith('attachments/') and body is None:
                        return response.read()
                    return json.load(response)
        except urllib.error.HTTPError as error:
            assert error.code == status, (path, error.code, status)

    return api


def resources(data, pid, config):
    import psycopg
    root = Path(data).resolve()
    files = {p.relative_to(root) for p in root.rglob('*')}
    assert not any(p.suffix == '.db' for p in files)
    # Shared pools may grow on demand, but never beyond one pool per store.
    with psycopg.connect(config['DATABASE_URL']) as db:
        pools = dict(db.execute("""SELECT application_name, count(*) FROM pg_stat_activity
            WHERE datname=current_database() AND pid<>pg_backend_pid() AND usename=current_user
            GROUP BY application_name"""))
        for name, limit in [('unum-core', 10), ('unum-hub', 5), ('unum-vault', 5)]:
            count = pools.pop(name, 0)
            assert 1 <= count <= limit, (name, count)
        assert not pools, pools
        schemas = db.execute('SELECT nspname FROM pg_namespace ORDER BY nspname').fetchall()
        for schema in ('public', 'unum_hub', 'unum_vault'):
            ledger = db.execute(f'SELECT version, success FROM {schema}._sqlx_migrations ORDER BY version').fetchall()
            assert ledger and all(success for _, success in ledger), schema
            if schema == 'public':
                assert [v for v, _ in ledger if v <= 67] == list(range(1, 68))
    proc = Path('/proc') / str(pid)
    if proc.exists():
        for children in proc.glob('task/*/children'):
            try:
                assert not children.read_text(encoding='utf-8').strip(), 'unexpected server child'
            except FileNotFoundError:  # short-lived worker thread
                pass
    return files, schemas


class AccountResources(unittest.TestCase):
    def test_shared_workers(self):
        # /proc cannot see per-user Tokio loops. Check both startup sites
        # and the account provisioning/request paths, not the shared worker.
        src = ROOT / 'crates/core/src'
        main = (src / 'main.rs').read_text(encoding='utf-8')
        self.assertEqual(main.count('scheduler::worker('), 1)
        self.assertEqual(main.count('.start_maintenance('), 1)
        scopes, marker, _ = (src / 'tenants.rs').read_text(encoding='utf-8').partition('fn start_maintenance(')
        self.assertTrue(marker)
        accounts = (src / 'api/accounts.rs').read_text(encoding='utf-8').split('#[cfg(test)]')[0]
        for source in (scopes, accounts):
            self.assertNotRegex(source, r'\b(?:tokio::spawn|scheduler::worker|AnyPoolOptions::new|'
                                        r'Db::connect|start_maintenance)\s*\(')


def main_and_chats(rows):
    # 0052 creates exactly one permanent global conversation per owner.
    main, = [c for c in rows if c['is_main'] is True]
    assert main['title'] == 'Unum' and main.get('project') is None and main['id']
    assert len({c['id'] for c in rows}) == len(rows)
    assert all(type(c['is_main']) is bool for c in rows)
    return main['id'], [c['id'] for c in rows if not c['is_main']]


def upgrade(data, config):
    import psycopg
    # Build a genuine pre-account schema, including SQLx's migration ledger.
    from argon2 import PasswordHasher
    password, token = secrets.token_urlsafe(), secrets.token_hex(32)
    chat, session = str(uuid4()), str(uuid4())
    provider = dict(id=str(uuid4()), name='Legacy', preset='openai-responses', base_url='https://api.openai.com/v1',
                    model='legacy-model', credential=None, bearer=False, header_names=[])
    with psycopg.connect(config['DATABASE_URL']) as db:
        migrate(db, 38)
        db.cursor().executemany('INSERT INTO settings VALUES (%s,%s)', [
            ('setup_completed', 'true'), ('llm', json.dumps(dict(providers=[provider], default_id=provider['id']))),
            ('admin_password_hash', json.dumps(PasswordHasher().hash(password)))])
        now = int(time.time())
        db.execute("INSERT INTO sessions VALUES (%s, 'legacy', %s, %s, %s, NULL)",
                   (session, hashlib.sha256(token.encode()).hexdigest(), now, now))
        db.execute("INSERT INTO conversations(id,title,created_at,updated_at) VALUES (%s, 'legacy', %s, %s)",
                   (chat, now, now))
    email = 'legacy@example.test'
    before_restart = None
    for initial in (email, 'ignored@example.test'):
        directory = data.parent / 'restart' if before_restart else data
        with server(directory, secrets.token_hex(12), CORE_INITIAL_EMAIL=initial, **config) as (addr, _):
            api = client(addr)
            me = api('me', token)
            assert me['role'] == 'admin' and me['email'] == email
            assert api('admin/users', token) == [me]
            main, regular = main_and_chats(api('conversations', token))
            assert regular == [chat] and main != chat
            if before_restart is not None:
                assert main == before_restart
            before_restart = main
            llm = api('settings/providers', token)
            assert llm['default_model'] == dict(provider=provider['id'], model='legacy-model')
            assert [(p['id'], p['name'], p['kind'], p['preset']) for p in llm['providers']] == [
                (provider['id'], 'Legacy', 'api_key', 'openai')]
            fresh = api('auth/login', body=dict(email=email, password=password, device_name='new'))
            assert api('me', fresh['token']) == me
    print('Legacy PostgreSQL upgrade, password, session and conversation survived restart.')


def check(data, config, mock):
    from websockets.sync.client import connect
    from websockets.exceptions import ConnectionClosed
    code = secrets.token_hex(12)
    password = secrets.token_urlsafe()
    email = 'member@example.test'
    admin = 'admin@example.test'

    def login(status=200):
        result = api('auth/login', body=dict(email=email.upper(), password=password,
                                             device_name='second'), status=status)
        return result and result['token']

    with server(data, code, **config) as (addr, pid):
        api = client(addr)
        a = api('setup', body=dict(setup_code=code, email=admin, password=password,
                                   device_name='primary'))['token']
        assert api('me', a)['role'] == 'admin'
        baseline = resources(data, pid, config)
        new = dict(email=email, display_name='Other', password=password, role='user')
        account = api('admin/users', a, new)
        user = 'admin/users/' + account['id']
        api('admin/users', a, {**new, 'email': email.upper()}, status=409)
        b = login()
        api('admin/users', b, status=403)
        assert a != b
        first = [main_and_chats(api('conversations', t)) for t in (a, b)]
        admin_main, member_main = [item[0] for item in first]
        assert admin_main != member_main and first == [(admin_main, []), (member_main, [])]
        for t, other in [(a, member_main), (b, admin_main)]:
            api('conversations/' + other + '/summary', t, status=404)
        for token in (a, b):
            assert re.fullmatch('[0-9a-f]{64}', token), 'expected unprefixed random session token'
            api('me', token[:-1], status=401)
            api('me', account['id'].replace('-', '') + '.' + token, status=401)
        for owner, other in ((a, b), (b, a)):
            sessions = api('sessions', owner)
            assert len(sessions) == 1 and sessions[0]['current']
            api('sessions/' + sessions[0]['id'], other, method='DELETE', status=404)
        for i in range(4):
            credentials = dict(email=f'growth{i}@example.test', password=secrets.token_urlsafe())
            added = api('admin/users', a, {**new, **credentials})
            t = api('auth/login', body=dict(**credentials, device_name='growth'))['token']
            assert api('me', t)['id'] == added['id']
            assert api('envs', t) == api('vault/secrets', t) == []
        assert api('me', b)['id'] == account['id']
        assert api('envs', b) == []
        api('envs', a, dict(name='same'))
        pair = api('envs', b, dict(name='same'))['pairing_token']
        assert re.fullmatch('[0-9a-f]{64}', pair)
        api('me', pair, status=401)
        api('auth/login', body=dict(password=password, device_name='legacy'), status=422)
        secret = api('vault/secrets', b, dict(kind='api_token', name='private',
                     origins=['https://example.test'], fields={'token': secrets.token_hex()}))
        assert api('vault/secrets', a) == []
        api('vault/secrets/' + secret['id'], a, method='DELETE', status=404)
        checked = api('llm/connections/check', b, dict(connection=dict(
            kind='custom', base_url=f'http://127.0.0.1:{mock}/v1', protocol='chat', auth='none')))
        saved = dict(draft_id=checked['draft_id'], name='mock', default_model='mock-model')
        api('settings/providers', a, saved, status=410)
        api('settings/providers', b, saved)
        assert not api('settings/providers', a)['providers']
        provider = api('settings/providers', b)['providers'][0]
        api('settings/providers/' + provider['id'], a, method='DELETE', status=404)
        labels = ((a, b, 'primary'), (b, a, 'secondary'))
        # Matching account must receive the change. Use the second account's
        # own write as a barrier rather than waiting for a negative timeout.
        with connect(f'ws://{addr}/api/events?token={a}') as left, connect(
            f'ws://{addr}/api/events?token={b}'
        ) as right, connect(f'ws://{addr}/devices/ws?token={b}') as device:
            snapshots = [json.loads(ws.recv(timeout=5))['resources'] for ws in (left, right)]
            assert snapshots[0]['instance_id'] != snapshots[1]['instance_id']
            device.send(json.dumps(dict(type='hello', platform='linux', tools=[])))
            update = json.loads(right.recv(timeout=5))['resources']
            assert update['collections']['sessions'] > snapshots[1]['collections']['sessions']
            assert not api('devices', a) and len(api('devices', b)) == 1
            api('skills', a, dict(name='event-test', description='test', body='primary'))
            changed = json.loads(left.recv(timeout=5))['resources']
            assert changed['collections']['sessions'] == snapshots[0]['collections']['sessions']
            assert changed['collections']['skills'] > snapshots[0]['collections']['skills']
        for owner, other, label in labels:
            skill = api('skills', owner, dict(name='same-skill', description='test', body=label))
            api('skills/' + skill['id'], other, status=404)
            assert api('skills/' + skill['id'], owner)['body'].strip() == label
        assert resources(data, pid, config) == baseline
        for owner, other, label in labels:
            obj = api('attachments?name=same.txt', owner, label.encode())
            path = 'attachments/' + obj['id']
            api(path, other, status=404)
            assert api(path, owner) == label.encode()
        files = resources(data, pid, config)
        with connect(f'ws://{addr}/ws?token={b}') as ws, connect(
            f'ws://{addr}/envd/connect?name=same', additional_headers={'Authorization': 'Bearer ' + pair}
        ) as env:
            env.send(json.dumps(dict(type='hello', env_name='same', os='test',
                                     hostname='private', envd_version='test')))
            for _ in range(50):
                if api('envs', b)[0]['state'] == 'connected':
                    break
                time.sleep(.02)
            assert api('envs', b)[0]['hostname'] == 'private'
            assert api('envs', a)[0]['state'] == 'disconnected'
            ws.send(json.dumps({'type': 'open'}))
            assert json.loads(ws.recv(timeout=5))['type'] == 'opened'
            ws.send(json.dumps({'type': 'user_message', 'text': '@say isolated'}))
            events = []
            while not events or events[-1]['type'] != 'turn_done':
                events.append(json.loads(ws.recv(timeout=10)))
            assert 'isolated' in ''.join(e['text'] for e in events if e['type'] == 'assistant_delta')
            main, (chat,) = main_and_chats(api('conversations', b))
            assert main == member_main and chat != admin_main
            assert main_and_chats(api('conversations', a)) == (admin_main, [])
            api('conversations/' + chat + '/items?before=5', a, status=404)
            api('conversations/' + chat + '/summary', a, status=404)
            api('conversations/' + chat, a, method='DELETE', status=404)
            assert main_and_chats(api('conversations', b)) == (member_main, [chat])
            assert api('search?scope=chat&q=isolated', b)['items']
            assert not api('search?scope=chat&q=isolated', a)['items']
            # Keep an idle live forwarder open while an account is revoked.
            api(user, a, {'status': 'disabled'}, method='PATCH')
            for channel in [ws, env]:
                try:
                    while True:
                        channel.recv(timeout=3)
                except ConnectionClosed:
                    pass
        api('me', b, status=401)
        login(401)
        api(user, a, {'status': 'active'}, method='PATCH')
        api('me', b, status=401)
        b = login()
        reset = api(user + '/password-reset', a, {})
        password = secrets.token_urlsafe()
        payload = dict(email=email, code=reset['code'], password=password)
        api('auth/reset', body=payload, status=204)
        api('auth/reset', body=payload, status=400)
        api('me', b, status=401)
        b = login()
    # Reattach only the persistent object volume; all other local state is fresh.
    restart = data.parent / 'restart'
    restart.mkdir()
    (data / 'objects').rename(restart / 'objects')
    data = restart
    with server(data, code, **config) as (addr, pid):
        api = client(addr)
        assert api('me', b)['id'] == account['id']
        assert main_and_chats(api('conversations', b)) == (member_main, [chat])
        assert main_and_chats(api('conversations', a)) == (admin_main, [])
        assert api('vault/secrets', b)[0]['id'] == secret['id']
        assert api('settings/providers', b)['providers'][0]['name'] == 'mock'
        assert len(api('envs', b)) == 1
        api(user, a, {'role': 'admin'}, method='PATCH')
        api('me', b, status=401)
        b = login()
        assert len(api('admin/users', b)) == 6
        assert resources(data, pid, config) == files
        api(user, b, {'status': 'disabled'}, method='PATCH', status=403)
        api(user + '/sessions', a, method='DELETE', status=204)
        api('me', b, status=401)
    print('Account isolation, mock chat, suspension, reset, restart and roles passed.')


if __name__ == '__main__':
    import signal
    from mock_llm import Handler, Server

    signal.signal(signal.SIGTERM, signal.default_int_handler)
    os.umask(0o077)

    AccountResources().test_shared_workers()
    with private_database() as (data, config):
        upgrade(data, config)
    with private_database() as (data, config), Server(('127.0.0.1', 0), Handler) as mock:
        thread = threading.Thread(target=mock.serve_forever, daemon=True)
        thread.start()
        try:
            check(data, config, mock.server_port)
        finally:
            mock.shutdown()
            thread.join()
