# /// script
# requires-python = ">=3.11"
# dependencies = ["moto[server]==5.2.7", "websockets>=14", "httpx>=0.27"]
# ///
"""Disposable PostgreSQL + Moto S3. Only the runner supplies a reserved stack."""

import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import re
import secrets
import signal
import subprocess
import sys
import tempfile
import time

from integration_stack import _stop, _lock_path
from verify_lock import file_lock

ROOT = Path(__file__).resolve().parents[1]
DATABASES = {'unum': 'DATABASE_URL', 'hub': 'HUB_DATABASE_URL', 'vault': 'VAULT_DATABASE_URL'}
MOTO = '''from moto.server import create_backend_app
from werkzeug.serving import make_server
s = make_server('0.0.0.0', 0, create_backend_app('s3'), threaded=True)
print(s.server_port, flush=True)
s.serve_forever()
'''


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def databases(env, prefix=''):
    for db, variable in DATABASES.items():
        env[variable] = f'postgres://unum:unum@postgres/{prefix}{db}'


def claim(source, env):
    # Refuse guessed or stale stack names. Only the live runner owns the
    # worktree/run, subnet and a fresh, single-use per-suite reservation.
    from integration import worktree_id
    wt = worktree_id()
    run = env['UNUM_IMAGE_TAG'].split('-')[-1]
    directory = ROOT / 'out/runs' / run
    record = Path(source.get('UNUM_EXTERNAL_RECORD', ''))
    require(env['UNUM_IMAGE_TAG'] == f'verify-{wt}-{run}' and directory.resolve() == directory
            and record.parent == directory and re.fullmatch(r'external(?:-[0-9]+)?\.stack', record.name)
            and record.resolve() == record and Path(env['ENV_FILE']) == directory / 'empty.env',
            'Invalid external run owner or record')
    require((directory / 'incomplete').is_file() and
            (directory / 'owner').read_text(encoding='ascii').strip() == wt and
            record.read_text(encoding='ascii').strip() == f"{env['STACK']} {env['NET']}",
            'Stale external reservation')
    for lock in (directory / 'active', _lock_path(int(env['NET'].split('.')[-1]))):
        require(lock.is_file(), 'Missing reservation lock')
        try:
            with file_lock(lock, timeout=0):
                raise RuntimeError('Inactive external reservation')
        except TimeoutError:
            pass
    record.with_suffix('.claimed').touch(exist_ok=False)


def environment(source):
    match = re.fullmatch(r'unum-([0-9a-f]{12}-[0-9a-f]{16})-[0-9]+', source.get('STACK', ''))
    require(match and source.get('UNUM_IMAGE_TAG') == 'verify-' + match[1], 'Invalid stack reservation')
    net = re.fullmatch(r'10\.241\.([1-9][0-9]{0,2})', source.get('NET', ''))
    require(net and int(net[1]) <= 254, 'Invalid network reservation')
    empty = Path(source.get('UNUM_COMPOSE_EMPTY', '')).resolve()
    require(empty.is_file() and empty.stat().st_size == 0, 'Expected an empty Compose env file')
    # Keep native process/CLI settings, not unrelated deployment or provider credentials.
    allowed = {'STACK', 'NET', 'UNUM_IMAGE_TAG', 'PATH', 'HOME', 'USER', 'LANG', 'TMP', 'TEMP',
               'TMPDIR', 'SYSTEMROOT', 'WINDIR', 'COMSPEC', 'PATHEXT', 'APPDATA', 'LOCALAPPDATA',
               'PROGRAMDATA', 'PROGRAMFILES', 'USERPROFILE', 'USERNAME', 'HOMEDRIVE', 'HOMEPATH',
               'SSH_AUTH_SOCK', 'XDG_RUNTIME_DIR', 'XDG_CONFIG_HOME', 'DOCKER_CONFIG', 'DOCKER_CONTEXT',
               'DOCKER_HOST', 'DOCKER_CERT_PATH', 'DOCKER_TLS_VERIFY', 'DOCKER_TLS', 'DOCKER_API_VERSION'}
    env = {k: v for k, v in source.items() if k.upper() in allowed or k.startswith('LC_')}
    env.update(ENV_FILE=str(empty), UNUM_PORT='0', UNUM_BIND='127.0.0.1', POSTGRES_PASSWORD='unum',
               CORE_FILES_S3_BUCKET='test', AWS_REGION='us-east-1', AWS_ALLOW_HTTP='true',
               AWS_ACCESS_KEY_ID='test', AWS_SECRET_ACCESS_KEY='test', AWS_EC2_METADATA_DISABLED='true',
               S3_IGNORE_SUBDOMAIN_BUCKETNAME='true', NO_PROXY='127.0.0.1,localhost', PYTHONUTF8='1')
    databases(env)
    return env


def fixture(cleanup, tmp, env, name, *args):
    # A regular file can be reopened while the child writes it on Windows.
    port = tmp / (name + '.port')
    with port.open('wb') as out, (tmp / (name + '.log')).open('wb') as err:
        process = subprocess.Popen([sys.executable, *args], cwd=ROOT, env=env,
                                   stdin=subprocess.DEVNULL, stdout=out, stderr=err)
        cleanup.callback(_stop, process)
    deadline = time.monotonic() + 15
    while process.poll() is None and time.monotonic() < deadline:
        with port.open('rb') as stream:
            line = stream.readline()
        if line.endswith(b'\n'):
            value = line.strip()
            if value.isdigit() and 0 < int(value) <= 65535:
                return int(value)
            break
        time.sleep(.03)
    raise RuntimeError(f'{name} failed to publish a port')


def ready(client, base):
    import httpx
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        try:
            if client.get(base + '/api/status', timeout=2).is_success:
                return
        except httpx.TransportError:
            pass
        time.sleep(.1)
    raise RuntimeError('core did not become ready')


class Stack:
    def __init__(self, tmp, env):
        self.env = env
        self.manifest = tmp / 'runs.json'
        overlay = tmp / 'test.yaml'
        # compose.test adds a browser dependency; remove it before dropping that service.
        overlay.write_text('services:\n  core:\n    depends_on: !reset []\n    restart: "no"\n    environment:\n'
                           '      CORE_SETUP_CODE: TEST-ONLY\n', encoding='utf-8')
        self.compose = ['docker', 'compose', '-p', env['STACK'], '--env-file', env['ENV_FILE'],
                        '-f', 'deploy/compose.yaml', '-f', 'deploy/compose.test.yaml',
                        '-f', 'deploy/compose.external.yaml', '-f', str(overlay),
                        '-f', 'deploy/compose.browser-disabled.yaml', '--profile', 'postgres']

    def run(self, *args, data=None, timeout=120):
        return subprocess.run(args, cwd=ROOT, env=self.env, check=True, input=data,
                              stdout=subprocess.PIPE, timeout=timeout).stdout

    def call(self, *args, **kwargs):
        return self.run(*self.compose, *args, **kwargs)

    def pg(self, sql, db='unum'):
        return self.call('exec', '-T', 'postgres', 'psql', '-U', 'unum', '-d', db,
                         '-At', '-v', 'ON_ERROR_STOP=1', '-c', sql).decode().strip()

    def resources(self, prefix=''):
        # Pools are lazy. Exclude the local observer and background processes.
        schemas = {}
        for db in DATABASES:
            name = prefix + db
            schemas[db] = self.pg("SELECT string_agg(nspname, ',' ORDER BY nspname) "
                                  "FROM pg_namespace WHERE nspname !~ '^pg_'", name)
            count = int(self.pg('SELECT count(*) FROM pg_stat_activity WHERE datname=current_database() '
                                "AND client_addr IS NOT NULL AND backend_type='client backend'", name))
            cap = 10 if db == 'unum' else 5
            print(f'{name}: {count}/{cap} connections; schemas: {schemas[db]}', file=sys.stderr)
            require(1 <= count <= cap, f'{name} pool outside budget')
        return schemas

    def start(self, client):
        self.call('up', '-d', '--timeout', '1', '--no-deps', '--no-build', '--pull', 'never',
                  '--force-recreate', 'core')
        address = self.call('port', 'core', '7000').decode().strip()
        require(re.fullmatch(r'127\.0\.0\.1:[0-9]+', address), 'Expected loopback core port')
        self.base = 'http://' + address
        ready(client, self.base)
        cid = self.call('ps', '-q', 'core').decode().strip()
        require(cid, 'Missing core container')
        info, = json.loads(self.run('docker', 'inspect', cid))
        require(info['HostConfig']['ReadonlyRootfs'] and info['State']['Running']
                and not info['RestartCount'] and all(m['Type'] != 'volume' and m.get('RW') is False for m in info['Mounts']),
                'Expected running read-only core without volumes or restarts')
        return cid

    def recovery(self, token, phase):
        self.run(sys.executable, 'scripts/background_recovery.py', self.base, phase,
                 str(self.manifest), data=token.encode('ascii'))

    def restore(self, victim):
        self.call('kill', '-s', 'SIGKILL', 'core')
        require(self.run('docker', 'wait', victim, timeout=20).strip() == b'137', 'Expected SIGKILL')
        # Check durable state, not just the final WebSocket frame.
        state = self.pg("""SELECT (SELECT count(*) FROM conversations WHERE running=2),
            (SELECT count(*) FROM conversation_entries WHERE stream='items'
             AND payload::jsonb#>>'{state,state}'='pending'),
            (SELECT string_agg(report->>'title', ',') FROM conversations,
             jsonb_array_elements(background_reports::jsonb) report)""")
        require(state == '1|1|RecoveryKeep', 'Unexpected stopped-server state')
        for db in DATABASES:
            self.pg('CREATE DATABASE restored_' + db)
            # Keep the small synthetic dump binary and in memory. Check both exit codes.
            dump = self.call('exec', '-T', 'postgres', 'pg_dump', '-U', 'unum', db)
            require(dump, 'Empty PostgreSQL dump')
            self.call('exec', '-T', 'postgres', 'psql', '-U', 'unum', '-v', 'ON_ERROR_STOP=1',
                      '-d', 'restored_' + db, data=dump)
        databases(self.env, 'restored_')


class API:
    def __init__(self, stack, client):
        self.stack = stack
        self.client = client
        self.token = None

    def request(self, method, path, *, status=None, **kwargs):
        headers = {'Authorization': 'Bearer ' + self.token} if self.token else {}
        response = self.client.request(method, self.stack.base + '/api/' + path, headers=headers, **kwargs)
        if status is not None:
            require(response.status_code == status, f'{method} {path}: expected {status}, got {response.status_code}')
        else:
            response.raise_for_status()
        return response

    def get(self, path):
        return self.request('GET', path).json()

    def post(self, path, **body):
        return self.request('POST', path, json=body)


def accounts(admin, member):
    for i in range(10):
        name = f'growth{i}' if i < 9 else 'member'
        device = 'growth' if i < 9 else 'member'
        creds = dict(email=name + '@example.test', password=secrets.token_urlsafe())
        owner = admin.post('admin/users', **creds, role='user', display_name=device.title()).json()['id']
        member.token = None
        member.token = member.post('auth/login', **creds, device_name=device).json()['token']
        require(member.get('me')['id'] == owner, 'Incorrect account')
        for endpoint in ('envs', 'vault/secrets', 'conversations'):
            require(member.get(endpoint) == [], f'Nonempty new account: {endpoint}')
    require(len(member.token) == 64 and '.' not in member.token, 'Expected opaque token')
    require(member.get('settings/providers')['providers'] == [], 'Shared provider')
    member.post('envs', name='member')
    member.post('vault/secrets', kind='api_token', name='member', origins=['https://example.test'],
                fields=dict(token=secrets.token_urlsafe()))
    obj = member.request('POST', 'attachments?name=probe.txt', content=b'member').json()['id']
    admin.request('GET', 'attachments/' + obj, status=404)
    return obj


def seed(stack, admin):
    admin.post('envs', name='desktop')
    admin.post('envs', name='temporary')
    admin.request('DELETE', 'envs/temporary')
    probe = admin.request('POST', 'attachments?name=probe.txt', content=b'round-trip').json()['id']
    primary = '(SELECT id FROM accounts WHERE is_primary=1)'
    stack.pg(f"""INSERT INTO model_catalog(owner_id,key,window_size,output_limit,updated_at)
        VALUES ({primary},'test-output',200000,53123,1);
        INSERT INTO capsule_ids(owner_id,id) VALUES ({primary},'counter'),({primary},'site');
        INSERT INTO capsule_projects(owner_id,id,title,code,storage) VALUES ({primary},'counter','Counter',
        'export default async (f,c)=>{{if(f.add){{await c.DB.prepare(''CREATE TABLE tally(n INTEGER)'').run();await c.DB.prepare(''INSERT INTO tally VALUES (?)'').bind(6).run()}}return String((await c.storage.get(''n''))+(await c.DB.prepare(''SELECT n FROM tally'').first()).n)}}','{{"n":7}}')""")
    result = admin.post('capsules/counter/run', revision=1, generation=0, fields={'add': 'yes'})
    require(result.json()['html'] == '13', 'Counter seed failed')
    # Seed a prior source as an approved edit would, then exercise real owner API writes.
    stack.pg(f"""INSERT INTO capsule_projects(owner_id,id,title,code,files) VALUES ({primary},'site','Site','',
        '{{"server.js":"export default {{fetch(r,e){{return e.ASSETS.fetch(r)}}}}","public/index.html":"<p>Restored</p>"}}');
        INSERT INTO capsule_history(owner_id,id,revision,title,code,files)
        SELECT owner_id,id,revision,title,code,files FROM capsule_projects WHERE owner_id={primary} AND id='counter';
        UPDATE capsule_projects SET revision=2,code='export default async ()=>0' WHERE owner_id={primary} AND id='counter'""")
    path = 'capsules/counter/manage'
    restored = admin.post(path, op='restore', revision=2, generation=1, source_revision=1).json()
    require(restored['revision'] == 3 and restored['generation'] == 1, 'Counter restore failed')
    copy = admin.post(path, op='duplicate', revision=3, generation=1).json()
    ident = copy['id']
    require(copy['generation'] == 0 and ident.isalnum(), 'Invalid duplicate')
    admin.post(f'capsules/{ident}/manage', op='delete', revision=1, generation=0)
    stack.pg(f"""INSERT INTO conversations(owner_id,id,title,created_at,updated_at,running)
        VALUES ({primary},'00000000-0000-4000-8000-000000000000','test',1,1,1)""")
    return probe, ident


def verify_restore(stack, admin, member, obj, probe, ident):
    member.request('GET', 'attachments/' + probe, status=404)
    # Missing revisions must be indistinguishable from stale ones.
    for name in ('counter', 'absent'):
        member.request('GET', f'capsules/{name}/source?revision=2', status=409)
    require(not member.get('capsules/-/library'), 'Shared capsule library')
    require(member.request('GET', 'attachments/' + obj).content == b'member', 'Missing member object')
    for path in ('envs', 'vault/secrets'):
        require([r['name'] for r in member.get(path)] == ['member'], f'Incorrect member {path}')

    def sql(query):
        return stack.pg(query, 'restored_unum')

    # Counting replies alone wouldn't detect duplicates within a report batch.
    history = sql("""SELECT payload::jsonb->>'content' FROM conversation_entries
        WHERE stream='history' AND payload::jsonb->>'role'='subagent_report'""")
    reports = [r for line in history.splitlines() for r in json.loads(line[line.index('['):])]
    require(sorted((r['title'], r['status']) for r in reports) ==
            [('RecoveryFail', 'failed'), ('RecoveryKeep', 'completed')], 'Unexpected recovery reports')
    require(sql("SELECT output_limit FROM model_catalog WHERE key='test-output'") == '53123', 'Lost model limit')
    require({e['name'] for e in admin.get('envs')} == {'desktop'}, 'Unlink did not persist')
    for name, revision, html in [('counter', 3, '13'), ('site', 1, '<p>Restored</p>')]:
        result = admin.post(f'capsules/{name}/run', revision=revision, fields={}).json()
        require(result['html'] == html, f'Incorrect restored {name}')
    rows = {r['id']: r for r in admin.get('capsules/-/library')}
    for name in ('counter', 'site'):
        row = rows[name]
        require(row['has_view'] is True and row['tools'] == [] and 'agent_tools' not in row,
                f'Incorrect library metadata for {name}')
    require([p['revision'] for p in admin.get('capsules/counter/history')] == [3, 2, 1], 'Lost revisions')
    require(admin.get('capsules/counter/source?revision=2') == dict(
        id='counter', title='Counter', revision=2, code='export default async ()=>0'), 'Wrong source')
    require(sql(f"SELECT id FROM capsule_ids WHERE id='{ident}' EXCEPT SELECT id FROM capsule_projects "
                'EXCEPT SELECT id FROM capsule_history') == ident, 'Incorrect deleted capsule state')
    require(admin.request('GET', 'attachments/' + probe).content == b'round-trip', 'S3 round trip failed')
    turn = sql("""SELECT running,payload FROM conversations JOIN conversation_entries ON conversation_id=id
        WHERE stream='items' AND id='00000000-0000-4000-8000-000000000000'""")
    require(re.search(r'^0\|.*Server restarted', turn, re.M), 'Interrupted turn not recovered')


def scenario(stack, client, mock_port):
    stack.call('up', '-d', '--wait', '--no-deps', '--no-build', 'postgres')
    victim = stack.start(client)
    admin, member = API(stack, client), API(stack, client)
    draft = admin.post('llm/connections/check', setup=dict(setup_code='TEST-ONLY'), connection=dict(
        kind='custom', base_url=f'http://host.docker.internal:{mock_port}/v1', protocol='chat',
        auth='none')).json()['draft_id']
    admin.token = admin.post('setup', email='admin@localhost.invalid', setup_code='TEST-ONLY',
                             password='00000000', device_name='test',
                             connection=dict(draft_id=draft, default_model='test')).json()['token']
    baseline = stack.resources()
    obj = accounts(admin, member)
    require(stack.resources() == baseline, 'Schemas changed after account growth')
    require(stack.pg('SELECT count(*) FROM accounts') == '11', 'Expected 11 accounts')
    probe, ident = seed(stack, admin)
    stack.recovery(admin.token, 'before')
    require(stack.call('ps', '-q', 'core').decode().strip() == victim, 'Core replaced before kill')
    stack.restore(victim)
    require(stack.start(client) != victim, 'Core was not recreated')
    stack.recovery(admin.token, 'after')
    require(stack.resources('restored_') == baseline, 'Schemas changed after restore')
    verify_restore(stack, admin, member, obj, probe, ident)


def check(env):
    import httpx
    with tempfile.TemporaryDirectory(prefix='unum-external-') as directory, ExitStack() as cleanup:
        tmp = Path(directory)
        key = tmp / 'key'
        key.write_bytes(secrets.token_bytes(32))
        cleanup.callback(key.chmod, 0o600)  # Windows cannot unlink a read-only key.
        key.chmod(0o444)
        env['VAULT_KEY_PATH'] = str(key)
        port = fixture(cleanup, tmp, env, 'moto', '-u', '-c', MOTO)
        mock_port = fixture(cleanup, tmp, env, 'mock', 'scripts/mock_llm.py', '--port', '0', '--host', '0.0.0.0')
        env['AWS_ENDPOINT'] = f'http://host.docker.internal:{port}'
        client = cleanup.enter_context(httpx.Client(timeout=20, trust_env=False))
        client.put(f'http://127.0.0.1:{port}/test', timeout=3).raise_for_status()
        stack = Stack(tmp, env)
        cleanup.callback(stack.call, 'down', '-t', '1', '-v', timeout=45)
        scenario(stack, client, mock_port)
    print('PostgreSQL restore, interrupted turn, S3 round trip and persistent unlink passed.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--reserved', action='store_true', required=True)
    parser.parse_args()
    try:
        env = environment(os.environ)
        claim(os.environ, env)
    except (RuntimeError, OSError) as exc:
        parser.error(str(exc))

    def terminate(signum, frame):
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGTERM, terminate)
    check(env)


if __name__ == '__main__':
    main()
