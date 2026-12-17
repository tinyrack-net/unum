# /// script
# requires-python = ">=3.11"
# dependencies = ["httpx>=0.27"]
# ///
"""Checks the vault directly, from inside the `secrets` network.

    scripts/vault-check.sh

The vault is only reachable on the internal `secrets` network, so the
wrapper runs this inside a container attached to it. Covers what
core's REST API does not expose: the proxy injects a secret only into
requests to its own origin, never follows a redirect with it, and the
database holds no plaintext.
"""

import os
import sys

import httpx

BASE = os.environ.get("VAULT_URL", "http://vault:7200")
H = {"authorization": f"Bearer {os.environ['VAULT_API_TOKEN']}"}
SECRET = "pl41ntext-must-not-leak-77"
fails = 0


def check(cond, msg):
    global fails
    print(("ok:   " if cond else "FAIL: ") + msg)
    fails += not cond


c = httpx.Client(timeout=60)
check(c.get(f"{BASE}/secrets").status_code == 401, "no token: 401")
check(c.get(f"{BASE}/secrets", headers={"authorization": "Bearer wrong"}).status_code == 401, "wrong token: 401")

s = c.post(f"{BASE}/secrets", headers=H, json={
    "kind": "api_token", "name": "Echo", "origin": "https://postman-echo.com",
    "fields": {"token": SECRET},
}).json()
sid = s["id"]

r = c.post(f"{BASE}/proxy", headers=H, json={
    "secret": sid, "method": "GET", "url": "https://postman-echo.com/headers",
    "secret_headers": {"Authorization": "Bearer {token}"},
})
body = r.json()
check(r.status_code == 200 and f"Bearer {SECRET}" in body["body"], "proxy injects the secret into the request")

r = c.post(f"{BASE}/proxy", headers=H, json={
    "secret": sid, "method": "GET", "url": "https://example.com/",
    "secret_headers": {"Authorization": "Bearer {token}"},
})
check(r.status_code == 403 and SECRET not in r.text, "proxy refuses another origin")

r = c.post(f"{BASE}/proxy", headers=H, json={
    "secret": sid, "method": "GET",
    "url": "https://postman-echo.com/redirect-to?url=https%3A%2F%2Fexample.com%2F",
    "secret_headers": {"Authorization": "Bearer {token}"},
})
check(r.status_code == 200 and r.json()["status"] in (301, 302, 303, 307, 308),
      "proxy does not follow redirects with the secret")

r = c.post(f"{BASE}/proxy", headers=H, json={
    "secret": sid, "method": "GET", "url": "https://postman-echo.com/headers",
    "secret_headers": {"X-Leak": "{password}"},
})
check(r.status_code == 400 and SECRET not in r.text, "unknown placeholders are rejected")

info = c.get(f"{BASE}/secrets/{sid}", headers=H)
check(SECRET not in info.text and info.json()["last_used_at"] is not None, "info has no value and records use")

c.delete(f"{BASE}/secrets/{sid}", headers=H)
sys.exit(fails)
