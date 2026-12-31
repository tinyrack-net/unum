# /// script
# requires-python = ">=3.11"
# dependencies = ["httpx>=0.27"]
# ///
"""Test the sealed vault directly; check authentication against the real server."""
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
import secrets
import sys
import threading

import httpx
from module_check import client

SECRET = secrets.token_hex(24)
fails = 0


def check(cond, msg):
    global fails
    print(("ok:   " if cond else "FAIL: ") + msg)
    fails += not cond


@contextmanager
def endpoint(redirect=None):
    # The test connection uses a local HTTP endpoint. Check the header
    # at the receiver without reflecting it in the response or logs.
    received = []

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            received.append((self.path, self.headers.get_all('Authorization') == [f'Bearer {SECRET}']))
            if self.path == '/redirect' and redirect:
                self.send_response_only(302)
                self.send_header('Location', redirect)
            else:
                self.send_response_only(200)
            self.send_header('Content-Length', '0')
            self.end_headers()

    with ThreadingHTTPServer(('127.0.0.1', 0), Handler) as server:
        thread = threading.Thread(target=server.serve_forever, args=(0.05,))
        thread.start()
        try:
            yield f'http://127.0.0.1:{server.server_port}', received
        finally:
            server.shutdown()
            thread.join()


def check_proxy(c, origin, other, received, blocked):
    created = c.post('/connections', json={'endpoint': origin, 'entry': {
        'kind': 'api_token', 'name': 'Fixture', 'origins': [origin], 'fields': {'token': SECRET},
    }})
    sid = created.json()['id']
    check(SECRET not in created.text and created.json()['last_used_at'] is None, 'new secret is sealed and unused')

    def proxy(url, headers=None):
        return c.post('/proxy', json={
            'secret': sid, 'method': 'GET', 'url': url,
            'secret_headers': headers or {'Authorization': 'Bearer {token}'},
        })

    r = proxy(origin + '/headers')
    check(r.status_code == 200 and r.json()['status'] == 200 and received == [('/headers', True)],
          'proxy injects the secret into the request')

    r = proxy(other + '/forbidden')
    check(r.status_code == 403 and SECRET not in r.text and not blocked, 'proxy refuses another origin')

    r = proxy(origin + '/redirect')
    check(r.status_code == 200 and r.json()['status'] == 302 and not blocked,
          'proxy does not follow redirects with the secret')

    r = proxy(origin + '/unknown', {'X-Leak': '{password}'})
    check(r.status_code == 400 and SECRET not in r.text, 'unknown placeholders are rejected')
    check(received == [('/headers', True), ('/redirect', True)] and not blocked,
          'only authorized requests reached the fixtures')

    info = c.get(f'/secrets/{sid}')
    check(SECRET not in info.text and info.json()['last_used_at'] is not None, 'info has no value and records use')
    check(c.delete(f'/secrets/{sid}').is_success, 'delete secret')


if __name__ == '__main__':
    url = os.environ['BASE'] + '/api/vault/secrets'
    with httpx.Client(timeout=60, trust_env=False) as c:
        check(c.get(url).status_code == 401, 'no token: 401')
        check(c.get(url, headers={'authorization': 'Bearer wrong'}).status_code == 401, 'wrong token: 401')

    with endpoint() as (other, blocked), endpoint(other + '/sink') as (origin, received), client() as c:
        check_proxy(c, origin, other, received, blocked)
    sys.exit(fails)
