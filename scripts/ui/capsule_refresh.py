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

HOST = ROOT / 'app/web/pod_host.js'
PAGE = {
    'internet': False, 'css': '',
    'html': '<p id="log"></p>',
    'js': """
      window.log = [];
      addEventListener('unum:refresh', e => log.push(e.detail));
      window.keys = Object.keys(unum);
      window.frozen = Object.isFrozen(unum);
    """,
}
MOUNT = """([page, capture]) => {
  window.view?.(); document.body.replaceChildren();
  const frame = document.createElement('iframe');
  window.calls = []; window.stops = 0; window.loads = 0; window.asks = 0;
  window.view = unumMountPod(frame, JSON.stringify(page), async data => {
    calls.push(JSON.parse(data));
    if (JSON.parse(data)[2] === '/api/slow') await new Promise(r => window.release = r);
    return JSON.stringify([200, 'text/plain', 'ok']);
  }, () => stops++, capture ? () => window.captured = true : undefined, undefined, {
    loaded: () => loads++,
    refresh: () => { asks++; return new Promise(r => window.answer = r); },
  });
  document.body.append(frame);
}"""


def opaque(page):
    page.wait_for_function("document.querySelector('iframe')?.contentWindow")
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
    page.wait_for_function('loads === 1')
    frame.wait_for_function('log.length === 1')
    check(frame.evaluate('log') == [status], 'only the three public fields may cross')
    check(frame.evaluate('[keys, frozen]') == [['refresh'], True], 'one capability only')
    check(frame.evaluate("(() => { try { void parent.document; return false } catch { return self.origin === 'null' } })()"),
          'the page left its opaque origin')

    # Concurrent calls share one request; a slow read does not hold it back.
    frame.evaluate("window.slow = fetch('/api/slow').then(r => r.text()); window.asked = Promise.all([unum.refresh(), unum.refresh()]); 0")
    page.wait_for_function('asks === 1 && calls.length === 1')
    done = {'state': 'succeeded', 'finishedAt': 5, 'message': None}
    page.evaluate('s => { answer(s); view.refreshed(s) }', json.dumps(done))
    check(frame.evaluate('asked') == [done, done], 'refresh() did not resolve to the status')
    frame.wait_for_function('log.length === 2')
    page.evaluate('release()')
    check(frame.evaluate('slow') == 'ok', 'slow read lost')
    check(page.evaluate('stops') == 0, 'valid traffic stopped the view')

    # Nothing crosses after disposal.
    page.evaluate('s => { view(); view.refreshed(s) }', json.dumps(done))
    page.wait_for_timeout(100)
    check(page.evaluate('[asks, stops]') == [1, 0], 'activity after disposal')

    # Captures are inert.
    page.evaluate(MOUNT, [PAGE, True])
    frame = opaque(page)
    check(frame.evaluate('unum.refresh()') == {'state': 'idle', 'finishedAt': None, 'message': None}, 'capture refreshed')
    page.wait_for_function('window.captured')
    check(page.evaluate('[asks, loads, stops]') == [0, 0, 0], 'capture reached the host')

    # A flood from the page stops the view rather than queueing.
    page.evaluate(MOUNT, [PAGE, False])
    frame = opaque(page)
    frame.evaluate("(async () => { for (let i = 0; i < 80; i++) await fetch('/api/x'); })(); 0")
    page.wait_for_function('stops === 1')
    check(page.evaluate('calls.length') <= 60, 'rate limit')
    page.close()
    print('ok   page bridge')


def native(browser):
    """The desktop and Android shell markup from Dart, with a fake native channel."""
    dart = (ROOT / 'app/lib/src/pages/pod_browser_native.dart').read_text(encoding='utf-8')
    template = dart.split('String podShell(', 1)[1].split("return '''", 1)[1].split("'''", 1)[0]
    host = HOST.read_text(encoding='utf-8').replace('</script>', r'<\/script>')
    encode = lambda v: base64.b64encode(json.dumps(v).encode()).decode()
    html = template.replace('$script', host).replace("'$data'", "'" + encode(PAGE) + "'")
    context = browser.new_context()
    page = context.new_page()
    page.add_init_script("if (self === top) { window.sent = []; window.UnumCapsule = {postMessage: d => sent.push(d)}; }")
    page.route('https://capsule.invalid/', lambda r: r.fulfill(body=html, content_type='text/html'))
    page.goto('https://capsule.invalid/')
    frame = opaque(page)
    page.wait_for_function("sent.includes('ready') && sent.includes('loaded')")
    frame.evaluate("window.slow = fetch('/api/slow').then(r => r.text()); window.asked = unum.refresh(); 0")
    page.wait_for_function("sent.includes('refresh') && sent.length === 4")
    done = {'state': 'succeeded', 'finishedAt': 5, 'message': None}
    # The refresh answer and an event arrive before the pending page reply.
    page.evaluate('d => unumCapsuleReply(d)', encode({'refresh': done}))
    page.evaluate('d => unumCapsuleReply(d)', encode({'requested': done}))
    check(frame.evaluate('asked') == done, 'native refresh answer')
    frame.wait_for_function('log.length === 1')
    page.evaluate('d => unumCapsuleReply(d)', encode([200, 'text/plain', 'ok']))
    check(frame.evaluate('slow') == 'ok', 'a push consumed the page reply')
    check('stopped' not in page.evaluate('sent'), 'native shell stopped')
    context.close()
    print('ok   native shell bridge')


class Handler(SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


TEXT = {
    'ko': dict(open='캡슐 열기', allow='허용하고 열기', saved='저장된 데이터로만 열기', again='다시 로그인',
               retry='다시 시도', refresh='새로고침', back='뒤로', close='탭 닫기'),
    'en': dict(open='Open capsule', allow='Allow and open', saved='Open saved data only', again='Sign in again',
               retry='Try again', refresh='Refresh', back='Back', close='Close tab'),
}


def screens(browser, url, out, lang):
    text = TEXT[lang]
    for device, size in [('desktop', (1280, 800)), ('mobile', (390, 844))]:
        for theme in ['light', 'dark']:
            def start(scene):
                page = browser.new_page(viewport=dict(zip(('width', 'height'), size)), color_scheme=theme,
                                        locale='ko-KR', has_touch=device == 'mobile', service_workers='block')
                page.errors = []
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
            page.get_by_role('switch').nth(2).wait_for()
            shot(page, '06-details-toggle')
            end(page)

            # As a person does: back to the library, then open the card. Both
            # answers must leave the capsule open with the right data.
            for answer, amount in [('allow', '$2,840'), ('saved', '$1,920')]:
                page = start('details')
                button(page, text['back']).last.click()
                page.locator('flt-semantics-host').get_by_role('button', name=re.compile('^Store sales')).first.click()
                button(page, text[answer]).wait_for()
                if answer == 'allow':
                    shot(page, '01-consent')
                button(page, text[answer]).click()
                total = page.frame_locator('iframe').locator('#total')
                expect(total).to_be_visible()
                page.wait_for_timeout(2500)
                expect(total).to_have_text(amount, timeout=8000)
                end(page)

            page = start('running')
            total = page.frame_locator('iframe').locator('#total')
            expect(total).to_have_text('$1,920')
            shot(page, '02-refreshing')
            end(page)

            page = start('updated')
            total = page.frame_locator('iframe').locator('#total')
            expect(total).to_have_text('$2,840', timeout=8000)
            shot(page, '03-updated')
            end(page)

            for scene, name in [('login', '04-login-required'), ('failed', '05-failed'), ('attention', '07-needs-attention')]:
                page = start(scene)
                action = button(page, text['again' if scene == 'login' else 'retry'])
                action.wait_for(timeout=8000)
                expect(page.frame_locator('iframe').locator('#total')).to_have_text('$1,920')
                shot(page, name)
                if scene == 'login':
                    action.click()
                    button(page, text['close']).wait_for()
                    expect(page.locator('iframe')).to_have_count(0)
                    shot(page, '08-sign-in-unavailable')
                    button(page, text['close']).click()
                    expect(page.frame_locator('iframe').locator('#total')).to_have_text('$1,920')
                elif scene == 'failed':
                    button(page, text['refresh']).click()
                    expect(action).to_have_count(0)
                    action.wait_for(timeout=8000)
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
