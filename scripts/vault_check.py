# /// script
# requires-python = ">=3.11"
# dependencies = ["httpx>=0.27"]
# ///
"""Test the sealed vault directly; check authentication against the real server."""
import os
import secrets
import sys

import httpx
from module_check import client

SECRET = secrets.token_hex(24)
fails = 0


def check(cond, msg):
    global fails
    print(("ok:   " if cond else "FAIL: ") + msg)
    fails += not cond


def check_proxy(c):
    origin, other = c.post('/receivers', json={'token': SECRET}).raise_for_status().json()

    def receipts():
        return c.get('/receivers').raise_for_status().json()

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
    check(r.status_code == 200 and r.json()['status'] == 200 and receipts() == [[['/headers', True]], []],
          'proxy injects the secret into the request')

    r = proxy(other + '/forbidden')
    check(r.status_code == 403 and SECRET not in r.text and not receipts()[1], 'proxy refuses another origin')

    r = proxy(origin + '/redirect')
    check(r.status_code == 200 and r.json()['status'] == 302 and not receipts()[1],
          'proxy does not follow redirects with the secret')

    r = proxy(origin + '/unknown', {'X-Leak': '{password}'})
    check(r.status_code == 400 and SECRET not in r.text, 'unknown placeholders are rejected')
    check(receipts() == [[['/headers', True], ['/redirect', True]], []],
          'only authorized requests reached the fixtures')

    info = c.get(f'/secrets/{sid}')
    check(SECRET not in info.text and info.json()['last_used_at'] is not None, 'info has no value and records use')
    check(c.delete(f'/secrets/{sid}').is_success, 'delete secret')


if __name__ == '__main__':
    url = os.environ['BASE'] + '/api/vault/secrets'
    with httpx.Client(timeout=60, trust_env=False) as c:
        check(c.get(url).status_code == 401, 'no token: 401')
        check(c.get(url, headers={'authorization': 'Bearer wrong'}).status_code == 401, 'wrong token: 401')

    with client() as c:
        check_proxy(c)
    sys.exit(fails)
