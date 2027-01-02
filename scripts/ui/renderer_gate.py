# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright==1.66.1"]
# ///
"""Exercise the server capture scripts in offline Chromium without Flutter or a server."""

import json
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WEB = ROOT / 'app/web'
SESSION = ROOT / 'crates/browser-hub/src/session'
SIZE = {'width': 480, 'height': 320}
FEATURES = ['camera', 'microphone', 'geolocation', 'clipboard-read', 'clipboard-write',
            'display-capture', 'fullscreen', 'payment', 'usb', 'serial']
VALUE = '확인'
ACTIONS = [{'fill': '#input', 'value': VALUE}, {'click': '#save'},
           {'expectText': '#result', 'value': '완료'}]
BUNDLE = {
    'internet': False,
    'html': '<input id="input"><button id="save">Save</button><div id="result"></div>',
    'css': '#result {width: 160px}',
    'js': '''
      const result = document.querySelector('#result');
      document.querySelector('#save').onclick = async () => {
        const response = await fetch('/api/state', {
          method: 'POST', headers: {'Content-Type':'application/json'},
          body: JSON.stringify({value: document.querySelector('#input').value})
        });
        result.textContent = (await response.json()).value;
      };
      fetch('https://renderer.invalid/blocked').then(
        () => console.error('unexpected fetch'),
        e => { window.fetchDenied = e instanceof TypeError; });
      document.addEventListener('securitypolicyviolation', e => {
        if (e.effectiveDirective === 'connect-src' && e.disposition === 'enforce')
          window.connectDenied = true;
      });
      const request = new XMLHttpRequest();
      request.open('GET', 'https://renderer.invalid/blocked');
      request.send();
    ''',
}


def reply(message):
    expected = [1, 'POST', '/api/state', '{"value":"확인"}', 'application/json']
    if json.loads(message) != expected:
        raise AssertionError(f'Unexpected channel request: {message}')
    return json.dumps([200, 'application/json', '{"value":"완료"}'])


def diagnostics(info):
    expected = {**SIZE, 'overflowX': False}
    if (any(info.get(k) != v for k, v in expected.items()) or '완료' not in info['text']
            or not any(box['id'] == 'result' and box['width'] == 160 for box in info['layout'])):
        raise AssertionError(f'Unexpected renderer diagnostics: {info}')


def check(context):
    failures = []
    page = context.new_page()
    page.set_default_timeout(6000)
    page.on('pageerror', lambda error: failures.append(str(error)))

    def intercept(route):
        failures.append(f'Unexpected network request: {route.request.url}')
        route.abort()

    context.route('**/*', intercept)
    # Like browser-hub, pass the bundle as data and keep the poll handle outside the guest.
    page.evaluate((WEB / 'capsule_host.js').read_text(encoding='utf-8'))
    mount = (SESSION / 'capsule_capture.js').read_text(encoding='utf-8')
    poll = page.evaluate_handle('(' + mount + ')', json.dumps(BUNDLE))
    frame = page.locator('iframe')
    if (frame.get_attribute('sandbox') != 'allow-scripts allow-forms'
            or frame.get_attribute('referrerpolicy') != 'no-referrer'):
        raise AssertionError('Unexpected sandbox or referrer policy')
    denied = {item.strip() for item in (frame.get_attribute('allow') or '').split(';')}
    for feature in FEATURES:
        if f"{feature} 'none'" not in denied:
            raise AssertionError(f'Missing explicit denial: {feature}')
    child = frame.element_handle().content_frame()
    child.wait_for_function('window.fetchDenied === true && window.connectDenied === true')
    checks = child.evaluate('''features => {
      function denied(read) {
        try { read(); return false; } catch (e) { return e.name === 'SecurityError'; }
      }
      return {
        opaque: origin === 'null' && parent !== window,
        parent: denied(() => parent.document),
        // Check both the disabled handle and the opaque parent boundary.
        local: localStorage === undefined && denied(() =>
          parent.localStorage),
        session: sessionStorage === undefined && denied(() =>
          parent.sessionStorage),
        channel: !window.UnumCapsule && !window.unumCapsuleReply,
        permissions: features.every(f => !document.featurePolicy.allowsFeature(f)),
        rtc: !window.RTCPeerConnection && !window.webkitRTCPeerConnection && !window.RTCIceTransport,
      };
    }''', FEATURES)
    failures.extend(name for name, ok in checks.items() if not ok)
    # Use a CDP isolated world for actions and diagnostics, not guest prototypes.
    cdp = context.new_cdp_session(page)
    tree = cdp.send('Page.getFrameTree')['frameTree']
    if 'childFrames' in tree:
        target = tree['childFrames'][0]['frame']
    else:
        cdp = context.new_cdp_session(child)
        target = cdp.send('Page.getFrameTree')['frameTree']['frame']
    if target['url'] != 'about:srcdoc':
        raise AssertionError(target['url'])
    world = cdp.send('Page.createIsolatedWorld', {'frameId': target['id']})['executionContextId']
    action = (WEB / 'capsule_action.js').read_text(encoding='utf-8')
    deadline = time.monotonic() + 6
    calls = 0
    acted = False
    for step in [*ACTIONS, None]:
        while True:
            if time.monotonic() > deadline:
                raise AssertionError(f'Renderer timed out: {step}, {failures}')
            result = poll.evaluate('(poll, acted) => poll(null, acted)', acted)
            acted = False
            if result is True:
                break
            if isinstance(result, str):
                calls += 1
                poll.evaluate('(poll, data) => poll(data, false)', reply(result))
            else:
                page.wait_for_timeout(30)
        if step is not None:
            outcome = cdp.send('Runtime.callFunctionOn', {
                'executionContextId': world, 'functionDeclaration': action,
                'arguments': [{'value': step}], 'returnByValue': True,
            })['result'].get('value')
            acted = True
            if outcome != {'ok': True}:
                raise AssertionError(f'Action failed: {step}, {outcome}')
    if failures or calls != 1:
        raise AssertionError(f'Renderer failures: {failures}, API calls: {calls}')
    layout = (WEB / 'capsule_layout.js').read_text(encoding='utf-8')
    diagnostics(cdp.send('Runtime.evaluate', {
        'expression': layout, 'contextId': world, 'returnByValue': True,
    })['result']['value'])


def main():
    from playwright.sync_api import sync_playwright

    with sync_playwright() as pw:
        with pw.chromium.launch() as browser:
            with browser.new_context(offline=True, service_workers='block', viewport=SIZE) as context:
                check(context)
    print('Offline renderer: opaque frame, permissions, network denial, API reply and diagnostics passed')


if __name__ == '__main__':
    main()
