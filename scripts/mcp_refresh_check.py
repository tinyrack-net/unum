# /// script
# requires-python = ">=3.11"
# dependencies = ["httpx"]
# ///
"""OAuth token refresh through the vault, against a fresh server.

    python3 scripts/mcp_test_server.py --port 8800 --token-ttl 2 &
    scripts/dev-deploy.sh
    uv run scripts/mcp_refresh_check.py

Connects the test OAuth server, waits for the access token to expire, and
checks that the next request refreshes it in the vault.
"""

import sys
import time
import urllib.parse

import httpx

B, L, H = "http://127.0.0.1:7000", "http://127.0.0.1:8800", "http://host.docker.internal:8800"
c = httpx.Client(timeout=60)
st = c.get(f"{B}/api/status").json()
tok = c.post(f"{B}/api/setup", json={
    "setup_code": "DEV-SETUP", "password": "00000000", "device_name": "refresh",
    "llm": {"base_url": st["llm_defaults"]["base_url"], "model": st["llm_defaults"]["model"]},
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
