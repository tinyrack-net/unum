# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright==1.66.1", "httpx", "websockets", "cryptography"]
# ///
"""A capsule refreshing itself from a signed-in site: real server, Chromium and web app.

uv run scripts/ui/capsule_refresh_live.py [out/capsule-refresh-live] [--no-build]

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
<script>document.querySelector('form').onsubmit=()=>confirm('Continue to Sample Mobile?');</script>'''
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
FILES = {
    'capsule.json': json.dumps({
        'tools': {'collect': {'description': 'Read each line', 'entry': 'collect.js', 'inputSchema': {'type': 'object'},
                              'calls': ['browser_open', 'browser_select', 'browser_wait', 'browser_blockers', 'browser_resolve']}},
        'refresh': {'tool': 'collect', 'minIntervalSeconds': 300, 'browser': {'profile': 'PROFILE_ID', 'origins': [SITE],
            'blockers': [{'type': 'modal', 'message': 'Sample usage unavailable', 'button': 'OK',
                          'action': 'dismiss', 'onResolved': 'report_error'}]}},
    }),
    'collect.js': COLLECT,
    'server.js': SERVER,
    'public/app.html': '<main><p>이번 달 데이터</p><ul id="rows"></ul><button id="save">메모 저장</button><p id="note"></p></main>',
    'public/app.css': ':root{color-scheme:light dark}body{margin:0;font:16px system-ui;background:light-dark(#f5f7fb,#12151c);'
                      'color:light-dark(#1b2437,#e6eaf4)}main{max-width:560px;margin:auto;padding:28px 20px}ul{list-style:none;padding:0}'
                      'li{display:flex;justify-content:space-between;padding:16px 0;border-top:1px solid light-dark(#d6dceb,#2c3344)}'
                      'button{font:inherit;padding:10px 16px}',
    'public/app.js': '''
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
      addEventListener('unum:refresh', ({detail}) => { if (detail.state === 'succeeded') load(); });
      load();''',
}
OLD = [[line, 1] for line in LINES]


class Capsule:
    def __init__(self, api, title):
        self.api, self.title = api, title
        self.profile = api.get('/api/browser/profiles').raise_for_status().json()[0]
        files = {path: text.replace('PROFILE_ID', self.profile['id']) for path, text in FILES.items()}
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

    async def shot(self, name):
        await self.page.wait_for_timeout(450)
        await self.page.screenshot(path=self.out / f'{name}-{self.device}-{self.theme}.png')

    async def sign_in(self):
        await self.button('다시 로그인').click()
        await self.button('완료').wait_for(timeout=15000)
        surface = self.host.get_by_label('실시간 브라우저 화면', exact=True).first
        await surface.wait_for(timeout=15000)
        await self.page.wait_for_timeout(2500)
        await self.shot('05-sign-in-page')

        async def press(y):
            box = await surface.bounding_box()
            at = box['x'] + box['width'] / 2, box['y'] + box['height'] * y
            await (self.page.touchscreen.tap(*at) if self.device == 'mobile' else self.page.mouse.click(*at))
            await self.page.wait_for_timeout(900)

        await press(.245)
        await self.page.keyboard.type('demo', delay=40)
        await press(.385)
        await self.page.keyboard.type('sample-pass', delay=40)
        await self.page.wait_for_timeout(400)
        await self.page.keyboard.press('Enter')
        await self.notice('Continue to Sample Mobile?', timeout=10000)
        await self.shot('05b-sign-in-dialog')
        await self.button('확인').click(timeout=5000)

    async def close(self):
        check(not self.errors, f'{self.device} {self.theme}: no page errors {self.errors}')
        await self.page.context.close()


def fresh(carrier):
    return [[line, carrier.used(i)] for i, line in enumerate(LINES)]


async def journey(app, api, carrier):
    where = f'{app.device} {app.theme}:'
    capsule = Capsule(api, f'통신사 사용량 {app.device} {app.theme}')
    carrier.month += 1
    await app.library()
    await app.launch(capsule)
    await app.button('허용하고 열기').wait_for(timeout=15000)
    check(not capsule.summary()['refresh'], f'{where} nothing is granted before the answer')
    await app.notice(capsule.profile['name'])
    await app.shot('01-consent')
    await app.button('허용하고 열기').click()
    # Only waiting from here: no click until the new data is on screen.
    await app.shows(OLD)
    await app.notice(re.compile('새 데이터를 가져오는 중'))
    check(capsule.status()['state'] == 'running', f'{where} saved data shows while the refresh runs')
    await app.shot('02-saved-while-refreshing')
    await app.shows(fresh(carrier))
    await app.notice(re.compile('기준 데이터'))
    first = await capsule.finished()
    check(first['state'] == 'succeeded', f'{where} all three lines updated without a click')
    await app.shot('03-updated')

    carrier.sessions.clear()
    known = fresh(carrier)
    carrier.month += 1
    await app.button('새로고침').click()
    lost = await capsule.finished(first['run'])
    check((lost['state'], lost['login_url'], lost['last_success_at'], lost['generation'])
          == ('login_required', SITE + '/login', first['last_success_at'], first['generation']),
          f'{where} an expired sign-in keeps the old data and its time')
    await app.button('다시 로그인').wait_for(timeout=10000)
    await app.shows(known)
    await app.shot('04-login-required')
    before = len(carrier.sessions)
    await app.sign_in()
    for _ in range(100):
        if len(carrier.sessions) > before:
            break
        await asyncio.sleep(.1)
    check(len(carrier.sessions) > before, f'{where} signed in through the in-app browser page')
    await app.page.wait_for_timeout(1500)
    await app.button('완료').click()
    again = await capsule.finished(lost['run'])
    check(again['state'] == 'succeeded', f'{where} the refresh after signing in succeeds ({again["state"]})')
    await app.shows(fresh(carrier))
    await app.notice(re.compile('기준 데이터'))
    await app.shot('06-signed-in-updated')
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
    await app.button('새로고침').click()
    await app.shows(fresh(carrier))
    forced = await capsule.finished(last['run'])
    check(forced['state'] == 'succeeded', 'the header button refreshes within the interval')

    async def begin(after):
        await app.button('새로고침').click()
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
    await app.button('다시 시도').wait_for(timeout=10000)
    await app.notice(re.compile('사이트에서 대화상자를 열어'))
    await app.shot('09-dialog-interrupted')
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
    await app.button('다시 시도').wait_for(timeout=10000)
    await app.shot('07-page-wrote-meanwhile')

    await begin(clash['run'])
    await asyncio.sleep(1)
    summary = capsule.summary()
    grant = dict(revision=summary['revision'], refresh=False, internet=False, personal_data=False)
    api.put(f'/api/capsules/{capsule.id}/permissions', json=grant).raise_for_status()
    loads = carrier.loads
    await asyncio.sleep(6)
    check(not capsule.summary()['refresh'] and carrier.loads <= loads + 1
          and capsule.data() == {'rows': known, 'note': '메모 보관됨'}, 'revoking the grant stops the run and stores nothing')
    revoked = api.post(f'/api/capsules/{capsule.id}/refresh', json=dict(revision=summary['revision'] + 1, force=True))
    check(revoked.status_code == 403, 'a revoked capsule cannot refresh')
    await app.shot('08-revoked-while-open')


async def chat(base, token, text):
    async with websockets.connect(base.replace('http', 'ws', 1) + '/ws?token=' + token) as ws:
        await ws.send(json.dumps({'type': 'open'}))
        await ws.send(json.dumps({'type': 'user_message', 'text': text}))
        events = []
        while not events or events[-1]['type'] != 'turn_done':
            events.append(json.loads(await asyncio.wait_for(ws.recv(), 60)))
        return events


async def run(cleanup, work, out, built):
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
        base = f'http://{HOST}:' + _start(cleanup, work, settings, 'unum-server', [
            built['UNUM_TEST_SERVER'], '--listen', f'{HOST}:0', '--data-dir', str(work / 'data'),
            '--web-dir', built['UNUM_TEST_WEB']], server=True)
        token = setup(base, device='refresh-live')
        api = httpx.Client(base_url=base, headers={'authorization': 'Bearer ' + token}, timeout=60)
        cleanup.callback(api.close)
        policy = api.get('/api/settings/policy').raise_for_status().json()
        api.put('/api/settings/policy', json={**policy, 'mode': 'auto'}).raise_for_status()
        profile = api.get('/api/browser/profiles').raise_for_status().json()[0]['id']
        call = json.dumps(dict(name='browser_open', arguments=dict(profile=profile, url=SITE + '/enter')))
        close = json.dumps(dict(name='browser_close', arguments=dict(profile=profile)))
        events = await chat(base, token, f'Open @call tool_execute {call} @call tool_execute {close} @say {{{{out:1}}}}')
        check(len(carrier.sessions) == 1, f'an earlier sign-in is saved ({[e["type"] for e in events][-3:]})')
        # Every default prompt stays on: only the capsule's own consent may replace it.
        policy = api.get('/api/settings/policy').raise_for_status().json()
        api.put('/api/settings/policy', json={**policy, 'mode': 'ask'}).raise_for_status()

        browser = await pw.chromium.launch()
        for device in ('desktop', 'mobile'):
            for theme in ('light', 'dark'):
                app = await App.open(browser, base, token, device, theme, out)
                try:
                    capsule = await journey(app, api, carrier)
                    if (device, theme) == ('desktop', 'light'):
                        await edges(app, api, carrier, capsule)
                except BaseException:
                    await app.page.screenshot(path=out / f'failed-{device}-{theme}.png')
                    (out / 'failed.txt').write_text(await app.host.aria_snapshot(), encoding='utf-8')
                    raise
                await app.close()
        await browser.close()
        await remote.close()


def main():
    args = [a for a in sys.argv[1:] if a != '--no-build']
    out = Path(args[0] if args else ROOT / 'out/capsule-refresh-live').resolve()
    out.mkdir(parents=True, exist_ok=True)
    os.chdir(ROOT)
    with tempfile.TemporaryDirectory(prefix='unum-refresh-', ignore_cleanup_errors=True) as tmp, ExitStack() as cleanup:
        work = Path(tmp).resolve()
        if '--no-build' in sys.argv:
            suffix = '.exe' if os.name == 'nt' else ''
            built = dict(environment(), UNUM_TEST_SERVER=str(ROOT / f'target/debug/unum-server{suffix}'),
                         UNUM_TEST_WEB=str(ROOT / 'app/build/native-profile'))
        else:
            with lease('rust'), lease('flutter'), (out / 'prepare.log').open('wb') as log:
                built = prepare(['ui-files'], work, environment(), log)
        asyncio.run(run(cleanup, work, out, built))
    print('Artifacts:', out)


if __name__ == '__main__':
    main()
