# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright==1.66.1"]
# ///
"""Capsule live refresh in real Chromium: the page bridge, then the demo app.

uv run scripts/ui/capsule_refresh.py bridge
uv run scripts/ui/capture.py capsules.refresh.failed   # builds app/build/capture
uv run scripts/ui/capsule_refresh.py screens [out/capsule-refresh] [ko]
"""

import base64
import json
import re
import sys
import threading
from functools import partial
from http.server import SimpleHTTPRequestHandler
from pathlib import Path

from playwright.sync_api import expect, sync_playwright

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from loopback_http import ThreadingHTTPServer  # noqa: E402

HOST = ROOT / 'app/web/capsule_host.js'
PAGE = {
    'internet': False, 'css': '',
    'html': '<button id="login">Login</button>',
    'js': """
      window.log = [];
      window.events = [];
      window.off = unum.on('refresh', s => events.push(s));
      window.code = p => p.catch(e => e.code);
      document.querySelector('#login').onclick = () => {
        window.bad = code(unum.browser.signIn({url:'https://x', profile:'x'}));
        window.loginResult = code(unum.browser.signIn());
        window.duplicate = code(unum.browser.signIn());
      };
      addEventListener('unum:refresh', e => log.push(e.detail));
      window.keys = Object.keys(unum);
      window.frozen = Object.isFrozen(unum);
    """,
}
MOUNT = """([page, capture]) => {
  window.view?.(); document.body.replaceChildren();
  const frame = document.createElement('iframe');
  window.calls = []; window.stops = 0; window.loads = 0; window.asks = 0;
  window.view = unumMountCapsule(frame, JSON.stringify(page), async data => {
    const packet = JSON.parse(data);
    calls.push(packet);
    if (packet[2].startsWith('/api/__unum/')) return JSON.stringify(window.reply);
    if (JSON.parse(data)[2] === '/api/slow') await new Promise(r => window.release = r);
    return JSON.stringify([200, 'text/plain', 'ok']);
  }, () => stops++, capture ? () => window.captured = true : undefined, undefined, {
    loaded: () => loads++,
    refresh: () => { asks++; return new Promise(r => window.answer = r); },
  });
  document.body.append(frame);
}"""


def wait_for(target, expression):
    # Poll from Python: wait_for_function may use eval, blocked by the shell CSP.
    for _ in range(250):
        if target.evaluate(f"Boolean({expression})"):
            return
        target.wait_for_timeout(20)
    raise AssertionError(expression)


def opaque(page):
    wait_for(page, "document.querySelector('iframe')?.contentWindow")
    for _ in range(100):
        frame = next((f for f in page.frames if f.url == 'about:srcdoc'), None)
        if frame and frame.evaluate("typeof window.log !== 'undefined'"):
            return frame
        page.wait_for_timeout(20)
    raise AssertionError('Capsule page did not start')


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def bridge(browser):
    page = browser.new_page()
    page.goto('about:blank')
    page.add_script_tag(path=str(HOST))

    # A state reported before the page is ready reaches it exactly once.
    page.evaluate(MOUNT, [PAGE, False])
    status = {'state': 'running', 'finishedAt': None, 'message': None}
    page.evaluate('s => view.refreshed(s)', json.dumps({**status, 'run': 'secret', 'login_url': 'https://x'}))
    frame = opaque(page)
    wait_for(page, 'loads === 1')
    wait_for(frame, 'log.length === 1')
    check(frame.evaluate('log') == [status], 'only the three public fields may cross')
    check(frame.evaluate('[keys, frozen]') == [['refresh', 'on', 'call', 'browser'], True], 'unexpected API')
    check(frame.evaluate("(() => { try { void parent.document; return false } catch { return self.origin === 'null' } })()"),
          'the page left its opaque origin')

    check(frame.evaluate('events') == [status], 'initial subscription')
    frame.evaluate("off(); off(); window.late = []; unum.on('refresh', s => late.push(s)); 0")
    check(frame.evaluate('late') == [status], 'missing replay')

    # Concurrent calls share one request; a slow read does not hold it back.
    frame.evaluate("window.slow = fetch('/api/slow').then(r => r.text()); window.asked = Promise.all([unum.refresh(), unum.refresh()]); 0")
    wait_for(page, 'asks === 1 && calls.length === 1')
    done = {'state': 'succeeded', 'finishedAt': 5, 'message': None}
    page.evaluate('s => { answer(s); view.refreshed(s) }', json.dumps(done))
    check(frame.evaluate('asked') == [done, done], 'refresh() did not resolve to the status')
    wait_for(frame, 'log.length === 2')
    page.evaluate('release()')
    check(frame.evaluate('slow') == 'ok', 'slow read lost')
    check(page.evaluate('stops') == 0, 'valid traffic stopped the view')

    check(frame.evaluate('[events, late]') == [[status], [status, done]], 'unsubscribe or delivery')
    page.evaluate("window.reply = [200, 'application/json', JSON.stringify({ok:true,result:0})]")
    check(frame.evaluate("unum.call('read')") == 0, 'falsy result')
    check(page.evaluate('calls.at(-1)') == [2, 'POST', '/api/__unum/call',
          '{"tool":"read","args":{}}', 'application/json'], 'call packet')
    for http, body, error in [(403, '{"ok":false,"error":"denied"}', 'denied'),
                              (409, 'changed', 'conflict'), (503, 'offline', 'network'),
                              (0, '', 'network'), (200, '{"ok":true}', 'invalid_response')]:
        page.evaluate('r => window.reply = r', [http, 'application/json', body])
        check(frame.evaluate("code(unum.call('read'))") == error, error)
    page.evaluate("window.reply = [200, 'application/json', JSON.stringify({ok:true})]")
    frame.evaluate("document.querySelector('#login').click()")
    check(frame.evaluate('loginResult') == 'user_activation_required', 'synthetic click')
    check(frame.evaluate("code(fetch('/api/__unum/sign-in',{method:'POST',body:'{}'}))") == 'forbidden',
          'raw sign-in')
    frame.locator('#login').click()
    check(frame.evaluate('Promise.all([bad,loginResult,duplicate])') ==
          ['invalid_arguments', {'ok': True}, 'user_activation_required'], 'click guard')
    check(page.evaluate('calls.at(-1)') == [8, 'POST', '/api/__unum/sign-in', '{}', 'application/json'],
          'sign-in packet or unexpected retry')
    idle = dict(status, state='idle')
    for result in [{'ok': True}, {'ok': False, 'error': 'cancelled'}]:
        page.evaluate('s => view.refreshed(s)', json.dumps(dict(idle, signIn=dict(result, profile='secret'))))
        wait_for(frame, 'log.at(-1).signIn?.ok === ' + json.dumps(result['ok']))
        check(frame.evaluate('late.at(-1)') == dict(idle, signIn=result), 'sign-in event')
        check(frame.evaluate("() => { let replay; unum.on('refresh', s => replay = s)(); return replay }") == idle,
              'sign-in replayed')
    check(page.evaluate('asks') == 1, 'unexpected forced refresh')

    # Nothing crosses after disposal.
    page.evaluate('s => { view(); view.refreshed(s) }', json.dumps(done))
    page.wait_for_timeout(100)
    check(page.evaluate('[asks, stops]') == [1, 0], 'activity after disposal')

    # Captures are inert.
    page.evaluate(MOUNT, [PAGE, True])
    frame = opaque(page)
    check(frame.evaluate('unum.refresh()') == {'state': 'idle', 'finishedAt': None, 'message': None}, 'capture refreshed')
    wait_for(page, 'window.captured')
    frame.locator('#login').click()
    check(frame.evaluate("Promise.all([loginResult,code(unum.call('read')),code(fetch('/api/__unum/call'))])") ==
          ['forbidden'] * 3, 'capture capabilities')
    check(page.evaluate('[asks, loads, stops, calls.length]') == [0, 0, 0, 0], 'capture reached the host')

    # A flood from the page stops the view rather than queueing.
    page.evaluate(MOUNT, [PAGE, False])
    frame = opaque(page)
    frame.evaluate("(async () => { for (let i = 0; i < 80; i++) await fetch('/api/x'); })(); 0")
    wait_for(page, 'stops === 1')
    check(page.evaluate('calls.length') <= 60, 'rate limit')
    page.close()
    print('ok   page bridge')


def native(browser):
    """The desktop and Android shell markup from Dart, with a fake native channel."""
    dart = (ROOT / 'app/lib/src/pages/capsule_browser_native.dart').read_text(encoding='utf-8')
    template = dart.split('String capsuleShell(', 1)[1].split("return '''", 1)[1].split("'''", 1)[0]
    host = HOST.read_text(encoding='utf-8').replace('</script>', r'<\/script>')
    encode = lambda v: base64.b64encode(json.dumps(v).encode()).decode()
    html = template.replace('$script', host).replace("'$data'", "'" + encode(PAGE) + "'")
    context = browser.new_context()
    page = context.new_page()
    page.add_init_script("if (self === top) { window.sent = []; window.UnumCapsule = {postMessage: d => sent.push(d)}; }")
    page.route('https://capsule.invalid/', lambda r: r.fulfill(body=html, content_type='text/html'))
    page.goto('https://capsule.invalid/')
    frame = opaque(page)
    wait_for(page, "sent.includes('ready') && sent.includes('loaded')")
    frame.evaluate("window.slow = fetch('/api/slow').then(r => r.text()); window.asked = unum.refresh(); 0")
    wait_for(page, "sent.includes('refresh') && sent.length === 4")
    done = {'state': 'succeeded', 'finishedAt': 5, 'message': None}
    # The refresh answer and an event arrive before the pending page reply.
    page.evaluate('d => unumCapsuleReply(d)', encode({'refresh': done}))
    page.evaluate('d => unumCapsuleReply(d)', encode({'requested': done}))
    check(frame.evaluate('asked') == done, 'native refresh answer')
    wait_for(frame, 'log.length === 1')
    page.evaluate('d => unumCapsuleReply(d)', encode([200, 'text/plain', 'ok']))
    check(frame.evaluate('slow') == 'ok', 'a push consumed the page reply')
    frame.evaluate("window.result = unum.call('read', {n:1}); 0")
    wait_for(page, 'sent.length === 5')
    check(json.loads(page.evaluate('sent.at(-1)')) == [2, 'POST', '/api/__unum/call',
          '{"tool":"read","args":{"n":1}}', 'application/json'], 'native call')
    failed = dict(done, state='failed', error='offline')
    page.evaluate('d => unumCapsuleReply(d)', encode({'refresh': failed}))
    page.evaluate('d => unumCapsuleReply(d)', encode([200, 'application/json', '{"ok":true,"result":42}']))
    check(frame.evaluate('result') == 42 and frame.evaluate('events') == [done, failed], 'native push')
    frame.locator('#login').click()
    wait_for(page, 'sent.length === 6')
    check(json.loads(page.evaluate('sent.at(-1)')) == [3, 'POST', '/api/__unum/sign-in', '{}', 'application/json'],
          'native sign-in')
    page.evaluate('d => unumCapsuleReply(d)', encode([200, 'application/json', '{"ok":false,"error":"stale"}']))
    check(frame.evaluate('loginResult') == 'stale', 'native sign-in failure')
    check('stopped' not in page.evaluate('sent'), 'native shell stopped')
    context.close()
    print('ok   native shell bridge')


class Handler(SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


TEXT = {
    'ko': dict(open='캡슐 열기', allow='허용하고 열기', running='새 데이터를 가져오는 중', updated='기준 데이터', again='다시 로그인',
               retry='다시 시도', refresh='새로고침'),
    'en': dict(open='Open capsule', allow='Allow and open', running='Getting new data', updated='Data from ', again='Sign in again',
               retry='Try again', refresh='Refresh'),
}


def screens(browser, url, out, lang):
    text = TEXT[lang]
    for device, size in [('desktop', (1280, 800)), ('mobile', (390, 844))]:
        for theme in ['light', 'dark']:
            def start(scene):
                page = browser.new_page(viewport=dict(zip(('width', 'height'), size)), color_scheme=theme,
                                        locale='ko-KR', has_touch=device == 'mobile', service_workers='block')
                page.errors = []
                page.add_init_script("addEventListener('unum:refresh', e => window.lastRefresh = e.detail.state)")
                page.on('pageerror', lambda e: page.errors.append(str(e)))
                page.goto(f'{url}/?scene=capsules.refresh.{scene}&lang={lang}')
                page.locator('flt-semantics-placeholder').evaluate('n => n.click()', timeout=30000)
                return page

            def button(page, name):
                return page.locator('flt-semantics-host').get_by_role('button', name=name, exact=True)

            def shot(page, name):
                page.wait_for_timeout(450)
                page.screenshot(path=out / f'{name}-{device}-{theme}.png')

            def end(page):
                check(not page.errors, page.errors)
                page.close()

            page = start('details')
            button(page, text['open']).wait_for()
            expect(page.get_by_role('switch')).to_have_count(0)
            shot(page, '06-details')
            end(page)

            # The consent scene has no automatic refresh. Only JS needs approval.
            page = start('consent')
            button(page, text['allow']).wait_for()
            expect(page.locator('iframe')).to_have_count(0)
            shot(page, '01-js-consent')
            button(page, text['allow']).click()
            expect(page.frame_locator('iframe').locator('#total')).to_have_text('$1,920')
            end(page)

            page = start('running')
            total = page.frame_locator('iframe').locator('#total')
            expect(total).to_have_text('$1,920')
            expect(page.locator('flt-semantics-host').get_by_label(re.compile(text['running']))).to_have_count(0)
            shot(page, '02-refreshing')
            end(page)

            page = start('updated')
            total = page.frame_locator('iframe').locator('#total')
            expect(total).to_have_text('$2,840', timeout=8000)
            expect(page.locator('flt-semantics-host').get_by_label(re.compile(text['updated']))).to_have_count(0)
            shot(page, '03-updated')
            end(page)

            for scene, name in [('login', '04-login-required'), ('failed', '05-failed'), ('attention', '07-needs-attention')]:
                page = start(scene)
                total = page.frame_locator('iframe').locator('#total')
                expect(total).to_have_text('$1,920')
                state = {'login': 'login_required', 'failed': 'failed', 'attention': 'needs_attention'}[scene]
                frame = total.element_handle().owner_frame()
                wait_for(frame, 'window.lastRefresh === ' + json.dumps(state))
                for key in ('again', 'retry', 'refresh'):
                    expect(button(page, text[key])).to_have_count(0)
                shot(page, name)
                end(page)
            print('ok   screens', device, theme, flush=True)


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else 'bridge'
    with sync_playwright() as pw:
        browser = pw.chromium.launch()
        if mode == 'bridge':
            bridge(browser)
            native(browser)
        elif mode == 'screens':
            out = Path(sys.argv[2] if len(sys.argv) > 2 else 'out/capsule-refresh')
            out.mkdir(parents=True, exist_ok=True)
            web = ROOT / 'app/build/capture'
            with ThreadingHTTPServer(('127.0.0.1', 0), partial(Handler, directory=web)) as server:
                threading.Thread(target=server.serve_forever, daemon=True).start()
                try:
                    screens(browser, f'http://127.0.0.1:{server.server_port}', out,
                            sys.argv[3] if len(sys.argv) > 3 else 'ko')
                finally:
                    server.shutdown()
        else:
            raise SystemExit(__doc__)
        browser.close()


if __name__ == '__main__':
    main()
