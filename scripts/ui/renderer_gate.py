# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright==1.66.1"]
# ///
"""Exercise the packaged offline capture shell without Flutter or a server."""

import base64
import json
from pathlib import Path

APP = Path(__file__).resolve().parents[2] / 'app'
URL = 'https://renderer.invalid/'
SIZE = {'width': 480, 'height': 320}
FEATURES = ['camera', 'microphone', 'geolocation', 'clipboard-read', 'clipboard-write',
            'display-capture', 'fullscreen', 'payment', 'usb', 'serial']
VALUE = '확인'
ACTIONS = [{'fill': '#input', 'value': VALUE}, {'click': '#save'},
           {'expectText': '#result', 'value': '완료'}]
BUNDLE = {
    'internet': False, 'actions': ACTIONS,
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


def encode(value):
    raw = json.dumps(value, ensure_ascii=False, separators=(',', ':')).encode()
    return base64.b64encode(raw).decode('ascii')


def shell():
    # Use _shell's actual HTML, including its CSP. Fail on template drift rather
    # than maintaining a second, potentially less restrictive copy here.
    dart = (APP / 'lib/src/pages/capture_renderer.dart').read_text(encoding='utf-8')
    template = dart.split('Future<String> _shell(', 1)[1].split("return '''", 1)[1].split("'''", 1)[0]
    host, action, layout, script = [
        (APP / 'web' / f'{name}.js').read_text(encoding='utf-8')
        for name in ('capsule_host', 'capsule_action', 'capsule_layout', 'capture_renderer')
    ]
    script = script.replace('/*ACTION*/null', action, 1).replace('/*LAYOUT*/null', layout, 1)
    for name, source in [('host', host), ('script', script)]:
        marker = '${' + name + r".replaceAll('</script>', r'<\/script>')}"
        if template.count(marker) != 1:
            raise ValueError(f'Unexpected Dart shell: {name}')
        template = template.replace(marker, source.replace('</script>', r'<\/script>'))
    return template.replace('${base64Encode(bytes)}', encode(BUNDLE))


def reply(message):
    expected = [1, 'POST', '/api/state', '{"value":"확인"}', 'application/json']
    if json.loads(message) != expected:
        raise AssertionError(f'Unexpected channel request: {message}')
    return encode([200, 'application/json', '{"value":"완료"}'])


def diagnostics(message):
    if not message.startswith('done:'):
        raise AssertionError(f'Expected capture completion, got {message}')
    info = json.loads(message[5:])
    expected = {**SIZE, 'errors': [], 'warnings': [], 'actionsOk': True,
                'actions': [{'step': n, 'ok': True} for n in range(1, len(ACTIONS) + 1)]}
    if (any(info.get(k) != v for k, v in expected.items()) or '완료' not in info['text']
            or not any(box['id'] == 'result' and box['width'] == 160 for box in info['layout'])):
        raise AssertionError(f'Unexpected renderer diagnostics: {info}')


def check(context):
    failures = []
    html = shell()
    page = context.new_page()
    page.set_default_timeout(6000)
    page.on('pageerror', lambda error: failures.append(str(error)))

    def intercept(route):
        request = route.request
        if request.url == URL and request.is_navigation_request() and request.frame == page.main_frame:
            route.fulfill(content_type='text/html; charset=utf-8', body=html)
        else:
            failures.append(f'Unexpected network request: {request.url}')
            route.abort()

    context.route('**/*', intercept)
    # No Playwright bindings in the child. The top-level mock only queues data.
    page.add_init_script('''if (window === top) {
      window.messages = [];
      window.UnumCapsule = {postMessage: data => {
        document.body.dataset.count = messages.push(data);
      }};
    }''')
    page.goto(URL)
    page.locator('body[data-count]').wait_for(state='attached')
    request = page.evaluate('messages[0]')
    page.evaluate('data => unumCapsuleReply(data)', reply(request))
    page.locator('body[data-count]:not([data-count="1"])').wait_for(state='attached')
    frame = page.locator('iframe')
    if (frame.get_attribute('sandbox') != 'allow-scripts allow-forms'
            or frame.get_attribute('referrerpolicy') != 'no-referrer'):
        raise AssertionError('Unexpected sandbox or referrer policy')
    denied = {item.strip() for item in (frame.get_attribute('allow') or '').split(';')}
    for feature in FEATURES:
        if f"{feature} 'none'" not in denied:
            raise AssertionError(f'Missing explicit denial: {feature}')
    child = frame.element_handle().content_frame()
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
        fetch: window.fetchDenied === true, csp: window.connectDenied === true,
      };
    }''', FEATURES)
    failures.extend(name for name, ok in checks.items() if not ok)
    messages = page.evaluate('messages')
    if failures or len(messages) != 2:
        raise AssertionError(f'Renderer failures: {failures}, messages: {messages}')
    diagnostics(messages[1])


def main():
    from playwright.sync_api import sync_playwright

    with sync_playwright() as pw:
        with pw.chromium.launch() as browser:
            with browser.new_context(offline=True, service_workers='block', viewport=SIZE) as context:
                check(context)
    print('Offline renderer: opaque frame, permissions, network denial, API reply and diagnostics passed')


if __name__ == '__main__':
    main()
