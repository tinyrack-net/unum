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
def compose(*args):
    cmd=['docker','--context','desktop-linux','compose','--env-file',str(empty),'-p',project,'-f','deploy/compose.yaml',*extra,'-f',str(private/'fixture.yaml'),*args]
    proc=subprocess.run(cmd,env=env,cwd=ROOT,encoding='utf8',capture_output=True,timeout=150)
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
class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self,*args):return None
client=build_opener(ProxyHandler({}),NoRedirect)
token=None
def api(path,payload=None,method=None):
    headers={'Content-Type':'application/json'}
    if token: headers['Authorization']='Bearer '+token
    request=Request(origin+'/api/'+path,headers=headers,method=method,data=json.dumps(payload).encode() if payload else None)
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
def install():
    files={f.relative_to(RADAR).as_posix():f.read_text(encoding='utf8') for f in RADAR.rglob('*') if f.is_file()}
    # Import a fixture-only copy. No feed requests, even when Run allows network.
    files['view.js']=files['server.js']
    files['server.js']="""
import view from './view.js';
export default {
  fetch(request, env) {
    return view.fetch(request, {
      ASSETS:env.ASSETS,
      permissions:{network:()=>'allow'},
      fetch:async () => new Response('<rss><channel><item><title>합성 기사</title><description>테스트</description></item></channel></rss>')
    });
  }
};
"""
    files['capsule.json']='{"tools":{}}'
    policy=api('settings/policy')
    key=api('capsules/-/import',dict(format='unum-capsule-v1',title='Synthetic Radar',files=files))['id']
    rules={**policy['rules'], f'capsule:run:{key}':'auto'}
    api('settings/policy',dict(policy,rules=rules),method='PUT')
    return key

def bridge(raw):
    _,method,path,body,mime=json.loads(raw)
    assert method=='POST' and path=='/api/collect' and mime=='application/json'
    req=dict(method=method,path=path,body=body,content_type=mime)
    r=api(f'capsules/{capsule}/http',dict(revision=1,request=req))['response']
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
            page.add_script_tag(path=str(ROOT/'app/web/capsule_host.js'))
            page.evaluate("assets=>{window.closeCapsule=unumMountCapsule(document.querySelector('iframe'),JSON.stringify(assets),raw=>callCore(raw),()=>{})}",assets)
            f=page.frame_locator('iframe')
            expect(f.locator('#count')).to_have_text('0건')
            f.locator('#collect').click()
            expect(f.locator('article')).to_have_count(4)
            f.locator('#query').fill('불일치')
            expect(f.locator('article')).to_have_count(0)
            f.locator('#query').fill('테스트')
            f.locator('#choices input').first.uncheck()
            f.locator('#collect').click()
            expect(f.locator('article')).to_have_count(3)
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
        capsule=install()
        verify_ui()
        print('guest iframe -> host -> HTTP -> worker; fresh synthetic feeds passed',flush=True)
        compose('stop','-t','30','core');compose('stop','-t','30','postgres')
        check_stopped('core','postgres')
        compose('up','-d','--no-build','--wait','--wait-timeout','90')
        assert ready()['configured'] is True
        with client.open(Request(origin+'/api/attachments/'+attachment,headers=headers),timeout=15) as res:
            assert res.read()==payload
        print('attachment roundtrip after restart:', 'Moto S3' if use_s3 else 'local volume', flush=True)
        verify_ui()
        print('fresh screen and independent requests after restart verified',flush=True)
    finally:
        compose('stop','-t','30')
        assert not compose('ps','-q')
        if sys.exc_info()[0] is None:
            check_stopped('core','postgres','browser',*(['moto'] if use_s3 else []))
        print('fixture stopped',flush=True)
