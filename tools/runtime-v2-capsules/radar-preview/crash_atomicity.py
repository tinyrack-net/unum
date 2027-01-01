"""Manual isolated Core crash test. Run with native Python 3.11+, no -O.
Fixture helpers adapted from compose_check.py. No builds, pulls or model calls.
"""
from concurrent.futures import ThreadPoolExecutor
from http.client import RemoteDisconnected
if not __debug__:
    raise RuntimeError('assertions required')
import json, os, re, secrets, subprocess, sys, time, uuid
from pathlib import Path
from urllib.request import build_opener, ProxyHandler, Request, HTTPRedirectHandler

ROOT=Path(__file__).resolve().parents[3]
if len(sys.argv) != 2 or not re.fullmatch(r'stack-[a-z0-9-]{6,48}', sys.argv[1]):
    raise SystemExit('Usage: python crash_atomicity.py stack-<local-image-tag>')
TAG = sys.argv[1]
project='unum-crash-'+uuid.uuid4().hex[:12]
private=ROOT/'target'/project
private.mkdir()
print('fixture',project,flush=True)
empty=private/'empty.env'
empty.touch()
setup=secrets.token_hex(20).upper()
(private/'fixture.yaml').write_text('services:\n  core:\n    restart: "no"\n    environment:\n      CORE_SETUP_CODE: ${LAB_SETUP:?}\n    ports: !override ["127.0.0.1::7000"]\n  postgres:\n    restart: "no"\n')
env={k:v for k,v in os.environ.items() if k.upper() in ('PATH','SYSTEMROOT','WINDIR','USERPROFILE','HOME','APPDATA','LOCALAPPDATA','TEMP','TMP','COMSPEC','PATHEXT','PROGRAMFILES','PROGRAMDATA','DOCKER_CONFIG','PROGRAMW6432')}
env.update(ENV_FILE=str(empty),UNUM_IMAGE_TAG=TAG,LAB_SETUP=setup,STACK=project)
def compose(*args,sql=None):
    cmd=['docker','--context','desktop-linux','compose','--env-file',str(empty),'-p',project,'-f','deploy/compose.yaml','-f','deploy/compose.browser-disabled.yaml','-f',str(private/'fixture.yaml'),*args]
    proc=subprocess.run(cmd,env=env,cwd=ROOT,input=sql,encoding='utf8',capture_output=True,timeout=150)
    if proc.returncode:raise RuntimeError('compose failed: '+args[0]+' '+proc.stderr[-220:].replace(setup,'[redacted]'))
    return proc.stdout.strip()
def pg(sql):
    return compose('exec','-T','-u','65532','postgres','psql','-XqAtw','-U','core','-d','core','-v','ON_ERROR_STOP=1',sql=sql)
class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self,*args):return None
client=build_opener(ProxyHandler({}),NoRedirect)
token=None
def api(path,payload=None):
    headers={'Content-Type':'application/json'}
    if token: headers['Authorization']='Bearer '+token
    request=Request(origin+'/api/'+path,headers=headers,data=json.dumps(payload).encode() if payload else None)
    with client.open(request,timeout=20) as response:return json.load(response)
def ready():
    global origin
    address=compose('port','core','7000')
    assert re.fullmatch(r'127[.]0[.]0[.]1:[0-9]+',address)
    origin='http://'+address
    for _ in range(100):
        try:return api('status')
        except (OSError,ValueError):time.sleep(.3)
    raise RuntimeError('not ready')
sys.path.insert(0, str(ROOT/'scripts'))
from integration_stack import reserve_network
with (private/'fixture.yaml').open('a') as f:
    f.write('''
networks:
  control: {ipam: {config: [{subnet: "${NET:?}.0/27"}]}}
  cdp: {ipam: {config: [{subnet: "${NET:?}.128/27"}]}}
''')
SERVER = """
export default {async fetch(request, env) {
  const step = new URL(request.url).pathname.slice(5);
  if (step === 'init') {
    await env.db.migrate(1, 'CREATE TABLE marks (label text primary key)');
  } else if (step === 'read') {
    return Response.json({rows: await env.db.query('SELECT label FROM marks ORDER BY label'),
                          last: await env.storage.get('last')});
  } else {
    await env.db.transaction(async db => {
      await db.execute('INSERT INTO marks(label) VALUES($1)', [step]);
      await env.storage.set('last', step);
    });
  }
  return Response.json({ok:true});
}};
"""

def call(step, generation):
    req = dict(method='GET', path='/api/'+step)
    if step != 'read':
        req.update(method='POST', body='{}', content_type='application/json')
    result = api('capsules/probe/http', dict(revision=1, generation=generation, request=req))
    assert result['response']['status'] == 200
    assert result['generation'] == generation + (step != 'read')
    return json.loads(result['response']['body'])

DOCKER = ['docker', '--context', 'desktop-linux']
def docker(*args):
    return subprocess.check_output([*DOCKER, *args], env=env, text=True, timeout=20).strip()

def admin(sql):
    return docker('exec', '-u', 'postgres', database, 'psql', '-XqAtw', '-d', 'core',
                  '-v', 'ON_ERROR_STOP=1', '-c', sql)

def verify(labels, gen, http=True):
    state = json.loads(admin(f"""SELECT json_build_array(generation,storage::json,
        (SELECT json_agg(label ORDER BY label) FROM {ns}.marks))
        FROM capsule_projects WHERE id='probe'"""))
    print('PG', state, flush=True)
    assert state == [gen, {'last': labels[-1]}, labels]
    if http:
        assert call('read', gen) == {'rows': [{'label': x} for x in labels], 'last': labels[-1]}
        print('HTTP matches', flush=True)

def interrupt():
    # The policy FOR SHARE is after the KV UPDATE in migration 0067.
    # Hold its conflicting row lock through SIGKILL, never through recovery.
    with subprocess.Popen([*DOCKER, 'exec', '-i', '-u', 'postgres', database,
                           'psql', '-XqAtw', '-d', 'core', '-v', 'ON_ERROR_STOP=1'],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=env) as gate:
        gate.stdin.write("BEGIN; SET LOCAL idle_in_transaction_session_timeout='20s'; "
                         "SELECT pg_backend_pid() FROM settings WHERE key='policy' FOR UPDATE;\n\\echo locked\n")
        gate.stdin.flush()
        try:
            blocker = int(gate.stdout.readline())
            assert gate.stdout.readline().strip() == 'locked'
            with ThreadPoolExecutor(1) as pool:
                request = pool.submit(call, 'interrupted', 2)
                until = time.monotonic() + 5
                while True:
                    evidence = admin(f"""SELECT pid,backend_xid,state,wait_event_type,wait_event,
                        pg_blocking_pids(pid) FROM pg_stat_activity a
                        WHERE usename='uc_{ns[2:]}_w' AND state='active' AND backend_xid IS NOT NULL
                        AND wait_event_type='Lock' AND {blocker}=ANY(pg_blocking_pids(pid))
                        AND query LIKE 'SELECT unum_api.finish(%'
                        AND 2=(SELECT count(DISTINCT relation) FROM pg_locks l WHERE l.pid=a.pid
                          AND granted AND mode='RowExclusiveLock' AND relation IN
                          ('{ns}.marks'::regclass,'public.capsule_projects'::regclass))""")
                    if evidence:
                        break
                    if request.done():
                        raise RuntimeError('early completion') from request.exception()
                    assert time.monotonic() < until, 'no transaction witness'
                assert not request.done()
                print('writer with both RowExclusiveLocks:', evidence, flush=True)
                assert docker('kill', '--signal=KILL', core) == core
                status = docker('inspect', '-f', '{{.State.Status}} {{.State.ExitCode}} {{.State.OOMKilled}}', core)
                print('core', status, flush=True)
                assert status == 'exited 137 false'
                try:
                    request.result(timeout=5)
                except (RemoteDisconnected, ConnectionResetError, ConnectionAbortedError) as exc:
                    print('HTTP', type(exc).__name__, flush=True)
                else:
                    raise RuntimeError('unexpected acknowledgment')
        finally:
            gate.communicate('ROLLBACK;\n', timeout=10)
            assert gate.returncode == 0
    pid = int(evidence.split('|')[0])
    deadline = time.monotonic() + 8
    while admin(f'SELECT 1 FROM pg_stat_activity WHERE pid={pid}'):
        assert time.monotonic() < deadline, 'writer survived'
    print('writer gone', flush=True)

with reserve_network(dict(env, DOCKER_CONTEXT='desktop-linux'), sys.stderr) as net:
    env['NET'] = net
    for kind, flags in [('container', '-aq'), ('volume', '-q'), ('network', '-q')]:
        assert not docker(kind, 'ls', flags, '--filter', 'name='+project)
    up = ('up', '-d', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '90')
    try:
        compose(*up)
        assert ready()['configured'] is False
        core = compose('ps', '-q', 'core')
        database = compose('ps', '-q', 'postgres')
        for cid in (core, database):
            assert re.fullmatch('[0-9a-f]{64}', cid)
            assert docker('inspect', '-f', '{{index .Config.Labels "com.docker.compose.project"}}', cid) == project
        started = admin('SELECT pg_postmaster_start_time()')
        token = api('setup', dict(email='probe@example.test', password=secrets.token_urlsafe(),
                                  device_name='fixture', setup_code=setup))['token']
        data = json.dumps({'capsule.json':'{"database":true}', 'server.js':SERVER,
                           'public/app.html':'<p>Probe</p>'})
        pg(f"""BEGIN; INSERT INTO capsule_ids(owner_id,id) SELECT id,'probe' FROM accounts WHERE is_primary=1;
        INSERT INTO capsule_projects(owner_id,id,title,code,files,epoch)
        SELECT id,'probe','Probe','',$fixture${data}$fixture$,gen_random_uuid()::text
        FROM accounts WHERE is_primary=1; COMMIT;""")
        call('init', 0)
        call('baseline', 1)
        ns = pg("SELECT namespace FROM unum_capsule_stores WHERE capsule='probe' AND state='active';")
        assert re.fullmatch('c_[0-9a-f]{32}', ns)
        verify(['baseline'], 2)
        interrupt()
        verify(['baseline'], 2, http=False)
        compose(*up, '--no-deps', '--force-recreate', 'core')
        assert ready()['configured'] is True
        assert compose('ps', '-q', 'core') != core and compose('ps', '-q', 'postgres') == database
        assert admin('SELECT pg_postmaster_start_time()') == started
        print('fresh Core, unchanged PostgreSQL', flush=True)
        verify(['baseline'], 2)
        call('recovered', 2)
        verify(['baseline', 'recovered'], 3)
    finally:
        compose('down', '-v', '-t', '15')
        print('dedicated fixture removed', flush=True)
