# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright==1.66.1"]
# ///
"""Fresh private Compose project only. Synthetic inputs, no model or feed traffic.
Build both images under a unique stack-<10 hex> tag. All resources are retained stopped.
"""
import json, os, re, secrets, subprocess, sys, time, uuid
from pathlib import Path
from urllib.request import build_opener, ProxyHandler, Request, HTTPRedirectHandler

from playwright.sync_api import sync_playwright, expect
ROOT=Path(__file__).resolve().parents[3]
RADAR=Path(__file__).resolve().parents[1]/'radar'
TAG=sys.argv[1]
use_s3=sys.argv[2:]==["--s3"]
assert re.fullmatch('stack-[a-f0-9]{10}',TAG)
project='unum-radar-'+uuid.uuid4().hex[:12]
private=ROOT/'target'/project
private.mkdir()
print('fixture',project,flush=True)
empty=private/'empty.env'
empty.touch()
setup=secrets.token_hex(20).upper()
(private/'fixture.yaml').write_text('services:\n  core:\n    restart: "no"\n    environment:\n      CORE_SETUP_CODE: ${LAB_SETUP:?}\n    ports: !override ["127.0.0.1::7000"]\n  browser:\n    restart: "no"\n  postgres:\n    restart: "no"\n')
env={k:v for k,v in os.environ.items() if k.upper() in ('PATH','SYSTEMROOT','WINDIR','USERPROFILE','HOME','APPDATA','LOCALAPPDATA','TEMP','TMP','COMSPEC','PATHEXT','PROGRAMFILES','PROGRAMDATA','DOCKER_CONFIG','PROGRAMW6432')}
env.update(ENV_FILE=str(empty),UNUM_IMAGE_TAG=TAG,LAB_SETUP=setup,STACK=project)
extra=[]
if use_s3:
    extra=['-f','deploy/compose.s3.yaml']
    env.update(CORE_FILES_S3_BUCKET='radar', AWS_REGION='us-east-1', AWS_ENDPOINT='http://moto:5000',AWS_ALLOW_HTTP='true', AWS_ACCESS_KEY_ID=secrets.token_hex(10), AWS_SECRET_ACCESS_KEY=secrets.token_hex(20))
    with (private/'fixture.yaml').open('a') as f:
        f.write("""  moto:
    image: motoserver/moto:5.2.7
    networks: [control]
    environment:
      S3_IGNORE_SUBDOMAIN_BUCKETNAME: 'true'
""")
def compose(*args,sql=None):
    cmd=['docker','--context','desktop-linux','compose','--env-file',str(empty),'-p',project,'-f','deploy/compose.yaml',*extra,'-f',str(private/'fixture.yaml'),*args]
    proc=subprocess.run(cmd,env=env,cwd=ROOT,input=sql,encoding='utf8',capture_output=True,timeout=150)
    if proc.returncode:raise RuntimeError('compose failed: '+args[0]+' '+proc.stderr[-220:].replace(setup,'[redacted]'))
    return proc.stdout.strip()
def check_stopped(*services):
    # Compose stop also succeeds after a timeout and SIGKILL. Check each
    # container before a restart can overwrite its previous exit status.
    rows=compose('ps','--all','--format','{{.Service}} {{.State}} {{.ExitCode}}',*services).splitlines()
    expected=sorted(f'{service} exited 0' for service in services)
    if sorted(rows)!=expected:
        raise RuntimeError(f'expected clean shutdown {expected}, got {rows}')
    print('clean shutdown:', ', '.join(rows), flush=True)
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
version=0
def bridge(raw):
    global version
    _,method,path,body,mime=json.loads(raw)
    assert method in ('GET','POST') and path.split('?')[0] in ('/api/setup','/api/search','/api/update')
    req=dict(method=method,path=path)
    if method=='POST':req.update(body=body,content_type=mime)
    result=api('capsules/radar/http',dict(revision=1,generation=version,request=req))
    version=result['generation'];r=result['response']
    assert r['status']==200
    return json.dumps([r['status'],r['content_type'],r['body']])
def verify_ui():
    assets={kind:(RADAR/f'public/app.{kind}').read_text(encoding='utf8') for kind in ['html','css','js']}
    with sync_playwright() as pw:
        browser=pw.chromium.launch()
        try:
            page=browser.new_page(offline=True,locale='ko-KR',viewport={'width':1280,'height':850})
            page.set_default_timeout(9000)
            page.expose_function('callCore',bridge)
            page.set_content('<style>body{margin:0}iframe{border:0;width:100%;height:100%;position:fixed}</style><iframe></iframe>')
            page.add_script_tag(path=str(ROOT/'app/web/pod_host.js'))
            page.evaluate("assets=>{window.closePod=unumMountPod(document.querySelector('iframe'),JSON.stringify(assets),raw=>callCore(raw),()=>{})}",assets)
            f=page.frame_locator('iframe')
            expect(f.locator('.bookmark')).to_have_count(1)
            f.locator('.bookmark').click()
            expect(f.locator('.bookmark')).to_have_attribute('aria-pressed','true')
            f.locator('.actions button:not(.chip)').first.click()
            f.locator('#tags').fill('테스트, 검증')
            f.locator('#edit .primary').click()
            expect(f.locator('.chip')).to_have_count(2)
            f.locator('#saved').click()
            expect(f.locator('#saved')).to_have_attribute('aria-pressed','true')
            expect(f.locator('.bookmark')).to_be_enabled()
            page.screenshot(path=str(private/'radar-verified.png'))
        finally:browser.close()
# Lease non-overlapping subnets like the integration runner. Preserved test
# stacks can exhaust the daemon's automatic pools; never prune other projects.
sys.path.insert(0, str(ROOT/'scripts'))
from integration_stack import reserve_network
from contextlib import ExitStack
with (private/'fixture.yaml').open('a') as f:
    f.write('''
networks:
  control: {ipam: {config: [{subnet: "${NET:?}.0/27"}]}}
  cdp: {ipam: {config: [{subnet: "${NET:?}.128/27"}]}}
''')
with ExitStack() as resources:
    env['NET']=resources.enter_context(reserve_network(dict(env,DOCKER_CONTEXT='desktop-linux'),sys.stderr))
    assert not compose('ps','--all','-q')
    try:
        if use_s3:
            compose('up','-d','--no-build','--wait','--wait-timeout','90','moto','postgres','browser')
            compose('exec','-T','moto','python','-c',"from urllib.request import Request,urlopen;assert urlopen(Request('http://127.0.0.1:5000/radar',method='PUT'),timeout=5).status==200")
        compose('up','-d','--no-build','--wait','--wait-timeout','90')
        assert ready()['configured'] is False
        token=api('setup',dict(email='radar@example.test',password=secrets.token_urlsafe(),device_name='e2e',setup_code=setup))['token']
        print('server, PG, Chrome ready; synthetic account setup passed',flush=True)
        headers={'Authorization':'Bearer '+token,'Content-Type':'application/octet-stream'}
        payload=secrets.token_bytes(32768)
        with client.open(Request(origin+'/api/attachments?name=radar.bin',data=payload,headers=headers),timeout=15) as res:
            attachment=json.load(res)['id']
        files={f.relative_to(RADAR).as_posix():f.read_text(encoding='utf8') for f in RADAR.rglob('*') if f.is_file()}
        data=json.dumps(files,ensure_ascii=False);assert '$fixture$' not in data
        pg(f"""BEGIN; INSERT INTO capsule_ids(owner_id,id) SELECT id,'radar' FROM accounts WHERE is_primary=1;
        INSERT INTO capsule_projects(owner_id,id,title,code,files,epoch) SELECT id,'radar','Radar','',$fixture${data}$fixture$,gen_random_uuid()::text FROM accounts WHERE is_primary=1; COMMIT;""")
        bridge(json.dumps([0,'POST','/api/setup','{}','application/json']))
        ns=pg("SELECT namespace FROM unum_capsule_stores WHERE capsule='radar' AND state='active';")
        assert re.fullmatch('c_[0-9a-f]{32}',ns)
        pg(f"SET ROLE uc_{ns[2:]}_w; INSERT INTO {ns}.items VALUES ('sample','flutter','PostgreSQL 연결 검증','https://example.invalid','합성 데이터',false,'[]',1);")
        verify_ui()
        assert version==3
        print('guest iframe -> host -> HTTP -> worker -> PG read, bookmark, tags passed',flush=True)
        compose('stop','-t','30','core');compose('stop','-t','30','postgres')
        check_stopped('core','postgres')
        compose('up','-d','--no-build','--wait','--wait-timeout','90')
        assert ready()['configured'] is True
        with client.open(Request(origin+'/api/attachments/'+attachment,headers=headers),timeout=15) as res:
            assert res.read()==payload
        print('attachment roundtrip after restart:', 'Moto S3' if use_s3 else 'local volume', flush=True)
        rows=json.loads(json.loads(bridge(json.dumps([0,'GET','/api/search?saved=true',None,None])))[2])['items']
        assert len(rows)==1 and rows[0]['tags']==['테스트','검증'] and rows[0]['saved']
        print('Core + PG restart and persisted saved items verified',flush=True)
    finally:
        compose('stop','-t','30')
        assert not compose('ps','-q')
        if sys.exc_info()[0] is None:
            check_stopped('core','postgres','browser',*(['moto'] if use_s3 else []))
        print('fixture stopped',flush=True)
