# /// script
# requires-python = ">=3.11"
# dependencies = ["httpx"]
# ///
"""OAuth token refresh through the vault, against a fresh server.

    scripts/test.sh mcp-refresh

Connects the test OAuth server, waits for the access token to expire, and
checks that the next request refreshes it in the vault.
"""

import os
import sys
import time
import urllib.parse

import httpx

B = os.environ.get("BASE", "http://127.0.0.1:7000")
L = os.environ.get("MCP_TEST_LOCAL", "http://127.0.0.1:8800")
H = os.environ.get("MCP_TEST_URL", "http://host.docker.internal:8800")
c = httpx.Client(timeout=60)
st = c.get(f"{B}/api/status").json()
checked = c.post(f"{B}/api/llm/connections/check", json={
    "setup": {"setup_code": "DEV-SETUP"}, "connection": {"kind": "server"}}).raise_for_status().json()
tok = c.post(f"{B}/api/setup", json={
    "email":"admin@localhost.invalid", "setup_code": "DEV-SETUP", "password": "00000000", "device_name": "refresh",
    "connection": {"draft_id": checked["draft_id"], "default_model": st["llm_defaults"]["model"]},
}).json()["token"]
h = {"authorization": f"Bearer {tok}"}
s = c.post(f"{B}/api/mcp", headers=h, json={"title": "OAuth", "url": f"{H}/oauth/mcp", "auth": "oauth"}).json()
url = c.post(f"{B}/api/mcp/{s['id']}/connect", headers=h).json()["authorize_url"]
cb = httpx.get(url.replace(H, L), follow_redirects=False).headers["location"]
httpx.get(B + "/oauth/callback?" + urllib.parse.urlparse(cb).query)
time.sleep(3)
r = c.post(f"{B}/api/mcp/{s['id']}/refresh", headers=h).json()
ok = r["status"] == "connected"
print(("ok:   " if ok else "FAIL: ") + f"an expired token is refreshed ({r['status']} {r.get('last_error')})")
sys.exit(0 if ok else 1)
