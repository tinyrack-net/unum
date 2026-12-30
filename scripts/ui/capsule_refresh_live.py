# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright==1.66.1", "httpx", "websockets", "cryptography"]
# ///
"""A capsule refreshing itself from a signed-in site: real server, Chromium and web app.

uv run scripts/ui/capsule_refresh_live.py [out/capsule-refresh-live] [--no-build]
uv run scripts/ui/capsule_refresh_live.py --no-build --dom-search  # debug server only, no Flutter

Builds the server and web app, then starts both with temporary data, a scripted model
and a synthetic phone-carrier site. The site is a real https origin: the server's own
disposable Chromium maps carrier.test to loopback and trusts that one throwaway key.
The server's https-only rule is untouched. No Docker, no real site, no user profile.
"""

import asyncio
import base64
import datetime
import hashlib
import json
import os
import re
import socket
import ssl
import sys
import tempfile
import threading
import time
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler
from pathlib import Path
from urllib.parse import parse_qs, urlparse

import httpx
import websockets
from playwright.async_api import async_playwright, expect

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from loopback_http import ThreadingHTTPServer  # noqa: E402
from native_build import prepare  # noqa: E402
from native_integration import environment  # noqa: E402
from native_stack import HOST, _environment, _start  # noqa: E402
from setup_fixture import setup  # noqa: E402
from verify_lock import lease  # noqa: E402

SITE = 'https://carrier.test'
LINES = ['010-0000-0001', '010-0000-0002', '010-0000-0003']
PHONE = ('Mozilla/5.0 (Linux; Android 15; Pixel 9) AppleWebKit/537.36 (KHTML, like Gecko) '
         'Chrome/140.0.0.0 Mobile Safari/537.36')


def check(condition, message):
    if not condition:
        raise AssertionError(message)
    print('ok  ', message, flush=True)


class Carrier:
    """Sign-in page, a select that stores the line and reloads, figures that start at 0."""

    def __init__(self):
        self.sessions, self.loads, self.month, self.delay = set(), 0, 1, .9
        self.serial = 0
        self.ready = set()
        self.interrupt = False
        self.popup, self.dismissals = None, 0

    def used(self, line):
        return self.month * 10 + line + 1

    def enter(self):
        self.serial += 1
        sid = f's{self.serial}'
        self.sessions.add(sid)
        return f'sid={sid}; Path=/; Secure; HttpOnly; Max-Age=86400'


STYLE = '''<meta name=viewport content="width=device-width"><link rel=icon href="data:,"><style>
body{margin:0;font:18px system-ui;background:#f4f6fb;color:#1b2437}h1{font-size:24px;position:absolute;top:4%;left:10%}
input,button{position:absolute;left:10%;width:80%;height:9%;box-sizing:border-box;font:inherit;padding:0 14px;border:1px solid #9aa7c4;border-radius:8px}
#u{top:20%}#p{top:34%}button{top:48%;background:#2747b8;color:white}</style>'''
LOGIN = STYLE + '''<title>Sample Mobile sign-in</title><h1>Sample Mobile</h1><form method=post action=/login>
<input id=u name=user placeholder="Demo ID" autocomplete=username><input id=p name=pass type=password placeholder="Password">
<button>Sign in</button></form>
<script>
// Synchronize the synthetic keyboard test with the remote document, not a fixed delay.
for (const field of document.querySelectorAll('input')) {
  field.onfocus=()=>fetch('/ready/'+field.id);
  field.oninput=()=>{if(field.value.length===(field.id==='u'?4:11))fetch('/ready/'+field.id+'-filled')};
}
document.querySelector('form').onsubmit=()=>confirm('Continue to Sample Mobile?');</script>'''
USAGE = '''<!doctype html><link rel=icon href="data:,"><title>Usage</title><h1>Data usage</h1>
<select aria-label="Line">%s</select><p>Used <b id=used>0</b> GB</p><p id=state>Loading usage</p><script>
const pick=document.querySelector('select'); pick.value=localStorage.line??'0';
pick.onchange=()=>{localStorage.line=pick.value;location.reload()};
fetch('/api/usage?line='+pick.value).then(r=>r.json()).then(d=>{
  if(d.popup){
    const modal=document.createElement('div');modal.className='modal-popup show';
    modal.style='position:fixed;inset:0;background:white;z-index:9000;display:grid;place-content:center';
    const label=document.createElement('p'), action=document.createElement('button');
    label.textContent=d.popup;action.textContent='OK';
    action.onclick=()=>{modal.remove();fetch('/dismissed')};
    modal.append(label,action);document.body.append(modal);
  }
  if(d.interrupted){alert('Synthetic carrier notice');return;}
  used.textContent=d.used;state.remove();
});
</script>''' % ''.join(f'<option value={i}>{line}</option>' for i, line in enumerate(LINES))


SCOPES_PAGE = """<!doctype html><title>Plan comparison</title>
<style>body{font:16px system-ui;margin:20px}iframe{width:98%;height:215px;border:1px solid #abc}</style>
<h1>Plan comparison</h1>
<iframe id="plans" title="Available plans" src="/scopes/frame"></iframe>
<iframe sandbox srcdoc="<b class='decoy'>Unreadable</b>" title="sandbox"></iframe>
<button id="replace" onclick="document.querySelector('#plans').src='/scopes/frame?new=1'">Reload</button>"""

SCOPES_FRAME = """<!doctype html><title>Available plans</title>
<style>body{font:16px system-ui;margin:16px}button{font:inherit}</style>
<div id="catalog"><a slot="offer" class="plan" href="/plans/basic">Basic plan</a></div>
<div id="closed"></div>
<script>
const catalog = document.querySelector('#catalog').attachShadow({mode:'open'});
catalog.innerHTML = `<slot name="offer">Fallback offer</slot> &middot; <span id="details"></span>`;
const details = catalog.querySelector('#details').attachShadow({mode:'open'});
details.innerHTML = `<a class="plan" href="/plans/plus">Plus plan</a>
  <div hidden><a class="plan decoy" href="/hidden">Hidden offer</a></div>
  <h2 id="status">Choose a plan</h2><button id="choose">Select Plus</button>`;
details.querySelector('#choose').onclick = () => {
  details.querySelector('#status').textContent = 'Plus selected';
  details.querySelector('#choose').remove();
};
document.querySelector('#closed').attachShadow({mode:'closed'}).innerHTML =
  `<a class="plan decoy" href="/closed">Closed offer</a>`;
</script>"""


def handler(carrier):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def answer(self, body='', status=200, kind='text/html; charset=utf-8', **headers):
            data = body.encode()
            self.send_response(status)
            for key, value in {'content-type': kind, 'cache-control': 'no-store', **headers}.items():
                self.send_header(key.replace('_', '-'), value)
            self.send_header('content-length', str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def signed_in(self):
            found = re.search(r'sid=(\w+)', self.headers.get('cookie') or '')
            return found and found[1] in carrier.sessions

        def do_GET(self):
            url = urlparse(self.path)
            if url.path.startswith('/ready/'):
                carrier.ready.add(url.path.split('/')[-1])
                return self.answer(status=204)
            if url.path == '/scopes':
                return self.answer(SCOPES_PAGE)
            if url.path == '/scopes/frame':
                return self.answer(SCOPES_FRAME)
            if url.path == '/search' and parse_qs(url.query) == {'q': ['mobile']}:
                return self.answer('''<title>Mobile search</title><nav><a href="/help">Help</a></nav>
                    <main><h1>Mobile results</h1>
                    <p>Compare monthly plans</p>
                    <div style="display:contents"><span style="display:contents">
                      <a class="result" href="/plans/basic"><strong>Basic plan</strong></a>
                    </span></div>
                    <div hidden><a class="result" href="/plans/hidden-decoy">Hidden decoy</a>
                      <p>Hidden body</p></div>
                    <div data-private><a class="result" href="/plans/private-decoy">Private decoy</a>
                      <p>Private body</p></div>
                    <a class="result" href="/plans/plus"
                       onclick="document.querySelector('h1').textContent='Plus selected'; return false">Plus plan</a>
                    <a href="/search?q=mobile&amp;page=2">Next page</a></main>''')
            if url.path == '/login':
                return self.answer(LOGIN)
            if url.path == '/enter':  # Preparation only: an earlier sign-in from a chat.
                return self.answer('<title>Welcome</title><p>Signed in</p>', set_cookie=carrier.enter())
            if url.path in ('/usage', '/api/usage') and not self.signed_in():
                return self.answer(status=303, location='/login')
            if url.path == '/usage':
                carrier.loads += 1
                return self.answer(USAGE)
            if url.path == '/dismissed':
                carrier.dismissals += 1
                return self.answer('ok')
            if url.path == '/api/usage':
                line = int(parse_qs(url.query)['line'][0])
                time.sleep(carrier.delay)
                if carrier.interrupt and line == 1:
                    return self.answer('{"interrupted":true}', kind='application/json')
                return self.answer(json.dumps({'used': carrier.used(line), 'popup': carrier.popup if line == 1 else None}), kind='application/json')
            self.answer('Not found', 404)

        def do_POST(self):
            form = parse_qs(self.rfile.read(int(self.headers.get('content-length') or 0)).decode())
            if form.get('user') == ['demo'] and form.get('pass') == ['sample-pass']:
                return self.answer(status=303, location='/usage', set_cookie=carrier.enter())
            self.answer(LOGIN, 401)

    return Handler


def certificate(work):
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, 'carrier.test')])
    now = datetime.datetime.now(datetime.timezone.utc)
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
            .serial_number(1).not_valid_before(now - datetime.timedelta(days=1))
            .not_valid_after(now + datetime.timedelta(days=2))
            .add_extension(x509.SubjectAlternativeName([x509.DNSName('carrier.test')]), False)
            .sign(key, hashes.SHA256()))
    path = work / 'carrier.pem'
    path.write_bytes(cert.public_bytes(serialization.Encoding.PEM) + key.private_bytes(
        serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
    spki = key.public_key().public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
    return path, base64.b64encode(hashlib.sha256(spki).digest()).decode()


def serve(cleanup, work, carrier):
    pem, pin = certificate(work)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(pem)
    server = ThreadingHTTPServer((HOST, 0), handler(carrier))
    server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
    server.handle_error = lambda *args: None  # Chromium drops speculative connections.
    threading.Thread(target=server.serve_forever, args=(.05,), daemon=True).start()
    cleanup.callback(server.server_close)
    cleanup.callback(server.shutdown)
    return server.server_port, pin


async def chromium(pw, port, pin):
    """The browser the server drives. Separate from the one showing the app."""
    with socket.socket() as probe:
        probe.bind((HOST, 0))
        cdp = probe.getsockname()[1]
    browser = await pw.chromium.launch(args=[
        f'--remote-debugging-port={cdp}', f'--remote-debugging-address={HOST}',
        f'--host-resolver-rules=MAP carrier.test:443 {HOST}:{port}, MAP * ~NOTFOUND, EXCLUDE {HOST}',
        f'--ignore-certificate-errors-spki-list={pin}'])
    return browser, f'http://{HOST}:{cdp}'


COLLECT = '''export default async (_, {tools, storage}) => {
  let page = await tools.call('browser_open', {profile:'PROFILE_ID', url:'%(site)s/usage'});
  if (page.includes('URL: %(site)s/login')) throw Error('LOGIN_REQUIRED %(site)s/login');
  const rows = [];
  for (const line of %(lines)s) {
    const ref = Number(page.match(/^\\[(\\d+)\\] combobox "Line"/m)[1]);
    await tools.call('browser_select', {profile:'PROFILE_ID', ref, value:line});
    page = await tools.call('browser_wait', {profile:'PROFILE_ID', text:'GB', gone:'Loading usage', timeout_ms:20000});
    const layer = (await tools.call('browser_blockers', {profile:'PROFILE_ID'})).blockers.find(x => x.blocking);
    if (layer?.actions.length === 1) {
      await tools.call('browser_resolve', {profile:'PROFILE_ID', id:layer.id, ref:layer.actions[0].ref});
      throw Error('Never treat a dismissal as a successful refresh');
    }
    if (!page.startsWith('Matched: true')) throw Error('still loading');
    if (page.match(/combobox "Line" selected: "(.*)"/)[1] !== line) throw Error('wrong line');
    rows.push([line, Number(page.replace(/\\s+/g, ' ').match(/Used (\\d+) GB/)[1])]);
  }
  await storage.set('rows', rows);
};''' % dict(site=SITE, lines=json.dumps(LINES))
SERVER = '''export default {async fetch(request, env) {
  const path = new URL(request.url).pathname;
  if (request.method === 'POST') await env.storage.set(path === '/api/seed' ? 'rows' : 'note', await request.json());
  return Response.json({rows:await env.storage.get('rows') ?? [], note:await env.storage.get('note') ?? ''});
}};'''
VIEW_JS = '''
      const show = ({rows, note}) => {
        document.querySelector('#rows').replaceChildren(...rows.map(([line, used]) => {
          const row = document.createElement('li');
          row.append(line, Object.assign(document.createElement('strong'), {textContent:used + ' GB'}));
          return row;
        }));
        document.querySelector('#note').textContent = note;
      };
      const load = async () => { const r = await fetch('/api/data'); if (r.ok) show(await r.json()); };
      document.querySelector('#save').onclick = async () => {
        const r = await fetch('/api/note', {method:'POST', headers:{'content-type':'application/json'}, body:'"메모 보관됨"'});
        if (r.ok) show(await r.json()); else document.querySelector('#note').textContent = 'failed ' + r.status;
      };
'''
FILES = {
    'capsule.json': json.dumps({
        'tools': {'local': {'view': True, 'description': 'Read the cached rows', 'entry': 'local.js', 'inputSchema': {'type':'object'}},
                  'collect': {'description': 'Read each line', 'entry': 'collect.js', 'inputSchema': {'type': 'object'},
                              'calls': ['browser_open', 'browser_select', 'browser_wait', 'browser_blockers', 'browser_resolve']}},
        'refresh': {'tool': 'collect', 'minIntervalSeconds': 300, 'browser': {'profile': 'PROFILE_ID', 'origins': [SITE],
            'blockers': [{'type': 'modal', 'message': 'Sample usage unavailable', 'button': 'OK',
                          'action': 'dismiss', 'onResolved': 'report_error'}]}},
    }),
    'local.js': "export default async (_, {storage}) => (await storage.get('rows') ?? []).length",
    'collect.js': COLLECT,
    'server.js': SERVER,
    'public/app.html': (
        '<main><h2>이번 달 데이터</h2><p id="status" role="status"></p><ul id="rows"></ul>'
        '<button id="refresh">새로고침</button> <button id="login" hidden>다시 로그인</button> '
        '<button id="save">메모 저장</button><p id="note"></p></main>'),
    'public/app.css': ':root{color-scheme:light dark}body{margin:0;font:16px system-ui;background:light-dark(#f5f7fb,#12151c);'
                      'color:light-dark(#1b2437,#e6eaf4)}main{max-width:560px;margin:auto;padding:28px 20px}ul{list-style:none;padding:0}'
                      'li{display:flex;justify-content:space-between;padding:16px 0;border-top:1px solid light-dark(#d6dceb,#2c3344)}'
                      'button{font:inherit;padding:10px 16px}',
    'public/app.js': VIEW_JS + '''
      const refresh = document.querySelector('#refresh');
      const login = document.querySelector('#login');
      const progress = document.querySelector('#status');
      const labels = {running:'사용량 조회 중', succeeded:'사용량 업데이트 완료', login_required:'통신사 로그인이 필요합니다',
                      needs_attention:'통신사 사이트 확인이 필요합니다', failed:'사용량을 업데이트하지 못했습니다'};
      unum.on('refresh', ({state, signIn}) => {
        progress.dataset.state = state;
        progress.textContent = signIn?.ok ? '로그인 창을 닫았습니다. 사용량을 새로고침하세요.' : labels[state] ?? '';
        login.hidden = state !== 'login_required';
        refresh.disabled = state === 'running';
        refresh.textContent = ['failed', 'needs_attention'].includes(state) ? '다시 시도' : '새로고침';
        if (state === 'succeeded') load();
      });
      refresh.onclick = () => unum.refresh();
      document.querySelector('#rows').ondblclick = async () => { progress.dataset.local = String(await unum.call('local', {})); };
      login.onclick = () => unum.browser.signIn();
      load();''',
}
OLD = [[line, 1] for line in LINES]


class Capsule:
    def __init__(self, api, title, *, view_only=False):
        self.api, self.title = api, title
        self.profile = api.get('/api/browser/profiles').raise_for_status().json()[0]
        files = {path: text.replace('PROFILE_ID', self.profile['id']) for path, text in FILES.items()}
        if view_only:
            files = {path: text for path, text in files.items() if path == 'server.js' or path.startswith('public/')}
            files['public/app.js'] = VIEW_JS + 'load();'
        export = dict(format='unum-capsule-v1', title=title, files=files)
        self.id = api.post('/api/capsules/-/import', json=export).raise_for_status().json()['id']
        body = dict(method='POST', path='/api/seed', body=json.dumps(OLD), content_type='application/json')
        api.post(f'/api/capsules/{self.id}/http', json=dict(revision=1, generation=0, request=body)).raise_for_status()

    def summary(self):
        rows = self.api.get('/api/capsules/-/library').raise_for_status().json()
        return next(row for row in rows if row['id'] == self.id)

    def status(self):
        revision = self.summary()['revision']
        return self.api.get(f'/api/capsules/{self.id}/refresh', params=dict(revision=revision)).raise_for_status().json()

    async def finished(self, after=None):
        for _ in range(300):
            status = self.status()
            if status['state'] != 'running' and status['run'] != after:
                return status
            await asyncio.sleep(.1)
        raise AssertionError('refresh did not finish')

    def data(self):
        body = dict(method='GET', path='/api/data', body=None, content_type=None)
        out = self.api.post(f'/api/capsules/{self.id}/http', json=dict(
            revision=self.summary()['revision'], generation=None, request=body)).raise_for_status().json()
        return json.loads(out['response']['body'])


class App:
    """One signed-in device showing the web app in Korean."""

    def __init__(self, page, base, device, theme, out):
        self.page, self.base, self.device, self.theme, self.out = page, base, device, theme, out
        self.host = page.locator('flt-semantics-host')
        self.frame = page.frame_locator('iframe')
        self.errors = []
        page.on('pageerror', lambda e: self.errors.append(str(e)))

    @classmethod
    async def open(cls, browser, base, token, device, theme, out):
        phone = dict(viewport=dict(width=390, height=844), has_touch=True, is_mobile=True, user_agent=PHONE)
        options = phone if device == 'mobile' else dict(viewport=dict(width=1280, height=800))
        context = await browser.new_context(color_scheme=theme, locale='ko-KR', **options)
        await context.add_init_script(
            "if (self === top) {" + ''.join(f"localStorage.setItem('flutter.core.{k}', {json.dumps(json.dumps(v))});"
                                            for k, v in [('url', base), ('token', token)]) + '}')
        app = cls(await context.new_page(), base, device, theme, out)
        await app.library()
        return app

    async def library(self):
        await self.page.goto(self.base + '/capsules')
        placeholder = self.page.locator('flt-semantics-placeholder')
        await placeholder.wait_for(state='attached', timeout=30000)
        # Phones accept only a click at the exact center.
        await placeholder.evaluate('''e => { const r = e.getBoundingClientRect(); e.dispatchEvent(new MouseEvent('click',
            {bubbles:true, clientX:r.left+r.width/2, clientY:r.top+r.height/2})); }''')

    def button(self, name):
        return self.host.get_by_role('button', name=name, exact=True)

    async def launch(self, capsule):
        await self.host.get_by_role('button', name=re.compile('^' + re.escape(capsule.title))).first.click(timeout=10000)

    async def leave(self):
        await self.button('뒤로').last.click()
        await expect(self.page.locator('iframe')).to_have_count(0)

    async def shows(self, rows, timeout=20000):
        await expect(self.frame.locator('#rows li')).to_have_text(
            [f'{line}{used} GB' for line, used in rows], timeout=timeout)

    async def notice(self, text, timeout=20000):
        found = self.host.get_by_text(text).or_(self.host.get_by_label(text)).first
        await found.wait_for(timeout=timeout)

    async def state(self, state):
        await expect(self.frame.locator('#status')).to_have_attribute('data-state', state, timeout=20000)
        await expect(self.frame.locator('#status')).to_be_visible()
        await expect(self.frame.locator('#login')).to_be_visible(visible=state == 'login_required')
        if state in ('needs_attention', 'failed'):
            await expect(self.frame.locator('#refresh')).to_have_text('다시 시도')
        # Flutter semantics only: the same controls are expected inside the capsule iframe.
        banner = re.compile('새로고침|기준 데이터|새 데이터를 가져|다시 로그인|다시 시도|사이트에서 대화상자를 열어')
        await expect(self.host.get_by_label(banner).or_(self.host.get_by_text(banner))).to_have_count(0)

    async def refresh(self):
        # A page cannot force more than one request per ten seconds.
        remaining = getattr(self, 'next_force', 0) - time.monotonic()
        if remaining > 0:
            await asyncio.sleep(remaining)
        self.next_force = time.monotonic() + 10.5
        await self.frame.locator('#refresh').click()

    async def shot(self, name):
        if self.theme != 'light':
            return
        await self.page.screenshot(path=self.out / f'{name}-{self.device}-{self.theme}.png')

    async def sign_in(self, carrier):
        carrier.ready.clear()
        async def ready(marker):
            for _ in range(100):
                if marker in carrier.ready:
                    return
                await asyncio.sleep(.05)
            raise AssertionError('Synthetic input not ready: ' + marker)
        await self.frame.locator('#login').click()
        # A capsule can request sign-in, but only a separate host action can open the profile.
        confirm = self.host.get_by_role('button', name=re.compile('^(다시 로그인|Sign in again)$'))
        await expect(self.host.get_by_role('button', name=re.compile('^(취소|Cancel)$'))).to_be_visible(timeout=10000)
        await expect(self.page.locator('iframe')).to_have_count(0)
        await confirm.click(timeout=10000)
        await self.button('완료').wait_for(timeout=15000)
        surface = self.host.get_by_label('실시간 브라우저 화면', exact=True).first
        await surface.wait_for(timeout=15000)
        await self.page.wait_for_timeout(2500)

        async def press(y):
            box = await surface.bounding_box()
            at = box['x'] + box['width'] / 2, box['y'] + box['height'] * y
            await (self.page.touchscreen.tap(*at) if self.device == 'mobile' else self.page.mouse.click(*at))
            await self.page.wait_for_timeout(900)

        await press(.245)
        await ready('u')
        await self.page.keyboard.insert_text('demo')
        await ready('u-filled')
        await press(.385)
        await ready('p')
        await self.page.keyboard.insert_text('sample-pass')
        await ready('p-filled')
        await self.page.wait_for_timeout(400)
        await self.page.keyboard.press('Enter')
        await self.notice('Continue to Sample Mobile?', timeout=10000)
        await self.button('확인').click(timeout=5000)

    async def close(self):
        check(not self.errors, f'{self.device} {self.theme}: no page errors {self.errors}')
        await self.page.context.close()


def fresh(carrier):
    return [[line, carrier.used(i)] for i, line in enumerate(LINES)]


async def ask_view(app, api):
    capsule = Capsule(api, f'화면 실행 승인 {app.device}', view_only=True)
    policy = api.get('/api/settings/policy').raise_for_status().json()
    rules = {**policy['rules'], f'capsule:run:{capsule.id}': 'ask'}
    api.put('/api/settings/policy', json={**policy, 'rules': rules}).raise_for_status()
    await app.library()
    await app.launch(capsule)
    await app.button('허용하고 열기').wait_for(timeout=15000)
    card = capsule.summary()
    check(card['run_allowed'] and card['internet'] and not card['browser'],
          'Run Ask waits for view consent even with fetch allowed')
    await expect(app.page.locator('iframe')).to_have_count(0)
    await app.button('허용하고 열기').click()
    await app.shows(OLD)
    check(capsule.summary()['browser'], 'Run Ask allows the approved view revision')
    await app.leave()


async def journey(app, api, carrier):
    where = f'{app.device} {app.theme}:'
    capsule = Capsule(api, f'통신사 사용량 {app.device} {app.theme}')
    carrier.month += 1
    await app.library()
    await app.launch(capsule)
    # Only waiting from here: no click until the new data is on screen.
    await app.shows(OLD)
    card = capsule.summary()
    check(card['refresh'] and card['browser'] and card['revision'] == 1,
          f'{where} global Auto renders JavaScript and refreshes without a revision change')
    await app.state('running')
    for _ in range(100):
        if capsule.status()['state'] == 'running':
            break
        await asyncio.sleep(.05)
    check(capsule.status()['state'] == 'running', f'{where} saved data shows while the refresh runs')
    await app.shot('02-saved-while-refreshing')
    await app.shows(fresh(carrier))
    await app.state('succeeded')
    first = await capsule.finished()
    check(first['state'] == 'succeeded', f'{where} all three lines updated without a click')
    await app.shot('03-updated')
    await app.frame.locator('#rows').dispatch_event('dblclick')
    await expect(app.frame.locator('#status')).to_have_attribute('data-local', str(len(LINES)))
    check(True, f'{where} explicit view tool sees shared storage')

    carrier.sessions.clear()
    known = fresh(carrier)
    carrier.month += 1
    await app.refresh()
    lost = await capsule.finished(first['run'])
    check((lost['state'], lost['login_url'], lost['last_success_at'], lost['generation'])
          == ('login_required', SITE + '/login', first['last_success_at'], first['generation'] + 1),
          f'{where} an expired sign-in keeps the old data and its time')
    await app.state('login_required')
    await app.shows(known)
    before = len(carrier.sessions)
    await app.sign_in(carrier)
    for _ in range(100):
        if len(carrier.sessions) > before:
            break
        await asyncio.sleep(.1)
    check(len(carrier.sessions) > before, f'{where} signed in through the in-app browser page')
    await app.page.wait_for_timeout(1500)
    await app.button('완료').click()
    # The remounted view receives the sign-in result, not proof of authentication.
    await app.state('idle')
    await expect(app.frame.locator('#status')).to_contain_text('사용량을 새로고침하세요')
    await app.shows(known)
    check(capsule.status()['run'] == lost['run'], f'{where} closing sign-in does not force a refresh')
    await app.refresh()
    again = await capsule.finished(lost['run'])
    check(again['state'] == 'succeeded', f'{where} the refresh after signing in succeeds ({again["state"]})')
    await app.shows(fresh(carrier))
    await app.state('succeeded')
    return capsule


async def edges(app, api, carrier, capsule):
    last = capsule.status()
    loads = carrier.loads
    await app.leave()
    await app.library()
    await app.launch(capsule)
    await app.shows(fresh(carrier))
    await app.page.wait_for_timeout(2000)
    check(capsule.status()['run'] == last['run'] and carrier.loads == loads,
          'reopening within the minimum interval does not visit the site')

    old = capsule.profile
    labels = dict(name='통신사', description='', previous_name=old['name'], previous_description=old['description'])
    api.put(f'/api/browser/profiles/{old["id"]}', json=labels).raise_for_status()
    card = capsule.summary()
    check(card['refresh'] and card['refresh_request']['profile_name'] == '통신사', 'renaming the profile keeps the approval')

    carrier.month += 1
    await app.refresh()
    await app.shows(fresh(carrier))
    forced = await capsule.finished(last['run'])
    check(forced['state'] == 'succeeded', 'the capsule button refreshes within the interval')

    async def begin(after):
        await app.refresh()
        for _ in range(100):
            status = capsule.status()
            if status['state'] == 'running' and status['run'] != after:
                return status
            await asyncio.sleep(.05)
        raise AssertionError('refresh did not start')

    carrier.month += 1
    # A late JavaScript alert after selecting the second line used to block
    # Page.getFrameTree. It must not publish partial rows or an error message
    # from the site. A later, explicit run must still be able to use the profile.
    prior = capsule.data()
    carrier.interrupt = True
    try:
        await begin(forced['run'])
        interrupted = await asyncio.wait_for(capsule.finished(forced['run']), timeout=18)
        check(interrupted['state'] == 'needs_attention' and capsule.data() == prior
              and interrupted['last_success_at'] == forced['last_success_at']
              and 'Synthetic carrier notice' not in json.dumps(interrupted),
              'late dialog stops collection promptly and preserves the last complete result')
    finally:
        carrier.interrupt = False
    await app.state('needs_attention')
    await app.shows(prior['rows'])
    after = interrupted['run']
    for message, count in [('Unexpected question', 0), ('Sample usage unavailable', 1)]:
        carrier.popup = message
        try:
            await begin(after)
            blocked = await capsule.finished(after)
            check(blocked['state'] == 'needs_attention' and capsule.data() == prior
                  and blocked['last_success_at'] == forced['last_success_at']
                  and carrier.dismissals == count,
                  f'only the exact approved popup can be dismissed; no partial rows ({blocked["state"]}, {carrier.dismissals})')
            await app.state('needs_attention')
            await app.shows(prior['rows'])
            after = blocked['run']
        finally:
            carrier.popup = None
    running = await begin(after)
    await app.leave()
    done = await capsule.finished(after)
    check(done['run'] == running['run'] and done['state'] == 'succeeded' and capsule.data()['rows'] == fresh(carrier),
          'closing the view does not stop the run')
    await app.library()
    await app.launch(capsule)
    await app.shows(fresh(carrier))

    known = fresh(carrier)
    carrier.month += 1
    await begin(done['run'])
    await app.frame.locator('#save').click()
    await expect(app.frame.locator('#note')).to_have_text('메모 보관됨', timeout=10000)
    clash = await capsule.finished(done['run'])
    check(clash['state'] == 'failed' and 'data changed during the refresh' in clash['message']
          and capsule.data() == {'rows': known, 'note': '메모 보관됨'},
          'a page POST during a refresh is kept and the refresh result dropped')
    await app.state('failed')
    await app.shows(known)

    await begin(clash['run'])
    await asyncio.sleep(1)
    summary = capsule.summary()
    # Ask blocks unattended execution but still allows the owner to inspect saved data.
    policy = api.get('/api/settings/policy').raise_for_status().json()
    rules = {**policy['rules'], f'capsule:run:{capsule.id}': 'ask'}
    api.put('/api/settings/policy', json={**policy, 'rules': rules}).raise_for_status()
    loads = carrier.loads
    await asyncio.sleep(6)
    check(not capsule.summary()['refresh'] and carrier.loads <= loads + 1
          and capsule.data() == {'rows': known, 'note': '메모 보관됨'}, 'revoking unattended execution stops the run and stores nothing')
    revoked = api.post(f'/api/capsules/{capsule.id}/refresh', json=dict(revision=summary['revision'], force=True))
    check(revoked.status_code == 403, 'a revoked capsule cannot refresh')


async def chat(base, token, text):
    async with websockets.connect(base.replace('http', 'ws', 1) + '/ws?token=' + token) as ws:
        await ws.send(json.dumps({'type': 'open'}))
        await ws.send(json.dumps({'type': 'user_message', 'text': text}))
        events = []
        while not events or events[-1]['type'] != 'turn_done':
            events.append(json.loads(await asyncio.wait_for(ws.recv(), 60)))
        return events


SEARCH_URL = SITE + '/search?q=mobile'
SEARCH = r"""export default async (_, ctx) => {
  const profile = 'search', tab = 'results';
  const page = await ctx.browser.open({profile, tab, url:'%s'});
  try {
    const dom = await ctx.tools.call('browser_snapshot', {profile, tab, format:'dom'});
    const links = [];
    for (const line of dom.split('\n')) {
      const match = line.match(/^\[(\d+)\] a parent=\d+ (\{.*\})$/);
      if (!match) continue;
      const attrs = JSON.parse(match[2]);
      if (attrs.class === 'result') links.push([attrs.href, Number(match[1])]);
    }
    const found = await page.waitFor('a.result', {timeoutMs: 1000});
    const doc = await page.document();
    const results = [...doc.querySelectorAll('a.result')];
    const clean = text => text.includes('Compare monthly plans') && !/decoy|Hidden body|Private body/i.test(text);
    const plus = 'a.result[href$="/plans/plus"]';
    const selectors = {
      text:await page.text('main h1'),
      visible:await page.exists(plus),
      decoy:await page.exists('a[href*="decoy"]'),
      href:await page.attribute(plus, 'href'),
      links:await page.links('a.result')
    };
    await page.click(plus);
    selectors.afterClick = await page.text('main h1');
    return {
      links, domClean:clean(dom), selectors,
      consistent:found?.ref === results[0]?.ref && results.every(a => page.openingSnapshot.includes(`[${a.ref}] link`)),
      projected:results.map(a => [a.getAttribute('href'), a.ref]),
      labels:results.map(a => a.textContent.trim()),
      documentClean:clean(doc.body.textContent) && !doc.querySelector('a[href*="decoy"]')
    };
  } finally {
    await page.close();
  }
};""" % SEARCH_URL


SCOPES_URL = SITE + '/scopes'
SCOPES = r"""export default async (_, ctx) => {
  const page = await ctx.browser.open({profile:'search', tab:'scopes', url:'%s'});
  try {
    const frame = await page.frame('#plans');
    const catalog = await frame.shadow('#catalog');
    const details = await catalog.shadow('#details');
    const deep = {deep:true};
    const before = {
      scoped:await details.text('#status'),
      deep:await page.text('#status', deep),
      links:await page.links('a.plan', deep),
      shallow:await page.exists('#catalog') || await frame.exists('#details') || await catalog.exists('#choose'),
      visible:await details.exists('#choose'),
      decoy:await page.exists('.decoy', deep)
    };
    await details.click('#choose');
    const after = {before, scoped:await details.text('#status'), deep:await page.text('#status', deep),
            removed:!(await details.exists('#choose'))};
    after.unreadable = (await page.scopes()).some(s=>s.type==='frame'&&!s.readable);
    await page.click('#replace');
    after.reloaded = !!(await page.waitFor('#choose',{deep:true, timeoutMs:3000}));
    try { await details.exists('#status'); after.stale=false; } catch(e) { after.stale=String(e).includes('stale'); }
    return after;
  } finally {
    await page.close();
  }
};""" % SCOPES_URL


async def run_dom_fixture(api, base, token, script, title):
    profile = api.post('/api/browser/profiles', json={'name': title}).raise_for_status().json()
    lookup = dict(description='Collect result links', entry='search.js', inputSchema={'type': 'object'},
                  calls=['browser_open', 'browser_snapshot', 'browser_click', 'browser_close'])
    manifest = dict(permissions={'profiles': ['search']}, tools={'lookup': lookup})
    files = {'capsule.json': json.dumps(manifest), 'search.js': script, 'server.js': 'export default {}'}
    source = dict(format='unum-capsule-v1', title=title, files=files)
    capsule = api.post('/api/capsules/-/import', json=source).raise_for_status().json()['id']
    path = f'/api/capsules/{capsule}/access'
    access = api.get(path).raise_for_status().json()
    access['profiles']['search'] = profile['id']
    access['tools'].update(dict.fromkeys(lookup['calls'], 'allow'))
    api.put(path, json=access).raise_for_status()
    args = json.dumps(dict(capsule=capsule, tool='lookup'))
    events = await chat(base, token, f'Search @call runtime_run {args} @say {{{{last}}}}')
    answer = ''.join(e['text'] for e in events if e['type'] == 'assistant_delta')
    try:
        return json.loads(answer)['result']
    except (ValueError, KeyError, TypeError) as error:
        raise AssertionError(f'{title}: expected a JSON capsule result') from error


async def dom_search(api, base, token):
    result = await run_dom_fixture(api, base, token, SEARCH, 'Search fixture')
    expected = [SITE + '/plans/basic', SITE + '/plans/plus']
    links = result['links']
    check([href for href, ref in links] == expected and result['domClean'],
          'format dom keeps visible results and body but excludes hidden and private content')
    check(result['consistent'], 'opening accessibility snapshot, selector wait and document agree on link refs')
    check(result['labels'] == ['Basic plan', 'Plus plan'] and result['documentClean'],
          'page.document() exposes only visible result labels and public body text')
    check(len({ref for href, ref in links}) == len(expected) and result['projected'] == links,
          'page.document() and format dom share distinct refs for the same links')
    selectors = result['selectors']
    check(selectors['visible'] is True and selectors['decoy'] is False,
          'page.exists() finds visible results but not hidden or private links')
    check(selectors['href'] == expected[1], 'page.attribute() returns the resolved Plus link')
    check(selectors['links'] == [dict(text=label, href=href, ref=ref)
                                 for label, (href, ref) in zip(result['labels'], links)],
          'page.links() returns only matching visible links in DOM order with their snapshot refs')
    check(selectors['text'] == 'Mobile results' and selectors['afterClick'] == 'Plus selected',
          'page.text() reflects the fixture heading change after page.click(selector)')


async def dom_scopes(api, base, token):
    result = await run_dom_fixture(api, base, token, SCOPES, 'Scopes fixture')
    before = result['before']
    check(before['visible'] is True and before['shallow'] is False,
          'frame and nested shadow scopes isolate selectors by default')
    check(before['scoped'] == before['deep'] == 'Choose a plan',
          'deep text reaches the same heading as explicit frame and shadow scopes')
    check(before['decoy'] is False and [(a['text'], a['href']) for a in before['links']] == [
        ('Basic plan', SITE + '/plans/basic'), ('Plus plan', SITE + '/plans/plus')],
        'deep links include the slotted offer once and skip hidden and closed-root offers')
    check(result['scoped'] == result['deep'] == 'Plus selected' and result['removed'] is True,
          'scoped click refreshes both the existing shadow scope and deep page queries')
    check(result['unreadable'] and result['reloaded'] and result['stale'],
          'sandbox is unreadable and a replaced frame invalidates old scopes')


async def run(cleanup, work, out, built, *, search=False):
    carrier = Carrier()
    async with async_playwright() as pw:
        port, pin = serve(cleanup, work, carrier)
        remote, cdp = await chromium(pw, port, pin)
        service, _ = _environment(built, work)
        llm = _start(cleanup, work, service, 'mock_llm', [
            sys.executable, '-B', str(ROOT / 'scripts/mock_llm.py'), '--host', HOST, '--port', '0'])
        settings = dict(service, CORE_SETUP_CODE='DEV-SETUP', LLM_API_KEY='mock', LLM_MODEL='mock-model',
                        LLM_BASE_URL=f'http://{HOST}:{llm}/v1', BROWSER_BACKEND='cdp', BROWSER_CDP_URL=cdp,
                        RUST_LOG='unum_server=info')
        argv = [built['UNUM_TEST_SERVER'], '--listen', f'{HOST}:0', '--data-dir', str(work / 'data')]
        if not search:
            argv.extend(['--web-dir', built['UNUM_TEST_WEB']])
        base = f'http://{HOST}:' + _start(cleanup, work, settings, 'unum-server', argv, server=True)
        token = setup(base, device='refresh-live')
        api = httpx.Client(base_url=base, headers={'authorization': 'Bearer ' + token}, timeout=60)
        cleanup.callback(api.close)
        policy = api.get('/api/settings/policy').raise_for_status().json()
        api.put('/api/settings/policy', json={**policy, 'mode': 'auto'}).raise_for_status()
        if search:
            # Capture the synthetic site in a separate context, not the capsule's private tab.
            preview = await remote.new_page(viewport={'width': 720, 'height': 360})
            await preview.goto(SEARCH_URL)
            await preview.screenshot(path=out / 'dom-search.png')
            await preview.goto(SCOPES_URL)
            await preview.screenshot(path=out / 'dom-scopes.png')
            await preview.frame_locator('#plans').locator('#choose').click()
            await preview.screenshot(path=out / 'dom-scopes-selected.png')
            await preview.close()
            await dom_search(api, base, token)
            await dom_scopes(api, base, token)
            await remote.close()
            return
        profile = api.get('/api/browser/profiles').raise_for_status().json()[0]['id']
        call = json.dumps(dict(name='browser_open', arguments=dict(profile=profile, url=SITE + '/enter')))
        close = json.dumps(dict(name='browser_close', arguments=dict(profile=profile)))
        events = await chat(base, token, f'Open @call tool_execute {call} @call tool_execute {close} @say {{{{out:1}}}}')
        check(len(carrier.sessions) == 1, f'an earlier sign-in is saved ({[e["type"] for e in events][-3:]})')
        browser = await pw.chromium.launch()
        for device in ('desktop', 'mobile'):
            for theme in ('light', 'dark'):
                app = await App.open(browser, base, token, device, theme, out)
                try:
                    if theme == 'light':
                        await ask_view(app, api)
                    capsule = await journey(app, api, carrier)
                    if (device, theme) == ('desktop', 'light'):
                        await edges(app, api, carrier, capsule)
                except BaseException:
                    (out / 'failed.txt').write_text(await app.host.aria_snapshot(), encoding='utf-8')
                    raise
                await app.close()
        await browser.close()
        await remote.close()


def main():
    search = '--dom-search' in sys.argv
    args = [a for a in sys.argv[1:] if a not in ('--no-build', '--dom-search')]
    out = Path(args[0] if args else ROOT / 'out/capsule-refresh-live').resolve()
    out.mkdir(parents=True, exist_ok=True)
    os.chdir(ROOT)
    with tempfile.TemporaryDirectory(prefix='unum-refresh-', ignore_cleanup_errors=True) as tmp, ExitStack() as cleanup:
        work = Path(tmp).resolve()
        if search or '--no-build' in sys.argv:
            suffix = '.exe' if os.name == 'nt' else ''
            built = dict(environment(), UNUM_TEST_SERVER=str(ROOT / f'target/debug/unum-server{suffix}'),
                         UNUM_TEST_WEB=str(ROOT / 'app/build/native-profile'))
        else:
            with lease('rust'), lease('flutter'), (out / 'prepare.log').open('wb') as log:
                built = prepare(['ui-files'], work, environment(), log)
        asyncio.run(run(cleanup, work, out, built, search=search))
    print('Artifacts:', out)


if __name__ == '__main__':
    main()
