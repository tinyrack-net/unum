#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["httpx", "pynacl", "pyotp"]
# ///
"""Checks browser-hub and the vault's browser endpoints directly.

Runs inside the compose network (see scripts/browser-check.sh), with
scripts/browser_test_site.py on the host at :8810.

* a page opens and is read as text and elements
* typing into a password field is refused; text typed into the echo page is
  shown, a vault-filled password never is
* sign-in fills username and password, then waits for a code across a
  three-step form; the values never appear in any response
* a vault secret of another origin is refused
* the browser is stateless: after closing it, a new browser is signed in
  again from the state sealed in the vault (no new sign-in on the site),
  including localStorage
"""

import os
import sys

import httpx
import pyotp
import base64
import json
import uuid
from nacl.public import Box, PrivateKey, PublicKey, SealedBox

HUB = "http://browser-hub:7300"
VAULT = "http://vault:7200"
SITE = os.environ.get("TEST_SITE_URL", "http://host.docker.internal:8810")
hub = httpx.Client(base_url=HUB, headers={"authorization": f"Bearer {os.environ['BROWSER_HUB_TOKEN']}"}, timeout=120)
vault = httpx.Client(base_url=VAULT, headers={"authorization": f"Bearer {os.environ['VAULT_API_TOKEN']}"}, timeout=30)
fails = 0


def check(ok, what):
    global fails
    print(("ok   " if ok else "FAIL ") + what, flush=True)
    fails += 0 if ok else 1


def act(sid, **a):
    r = hub.post(f"/sessions/{sid}/act", json=a)
    if r.status_code != 200:
        return {"error": r.json().get("error")}
    return r.json()


def ref(view, name):
    return next(e["ref"] for e in view["elements"] if name.lower() in e["name"].lower())


stats = lambda: httpx.get(f"{SITE}/stats").json()["logins"]  # noqa: E731

check(vault.post("/secrets", json={"kind": "login", "name": "Legacy", "origin": SITE,
                                  "fields": {"totp": "not-a-code"}}).status_code == 400,
      "the vault rejects new login seeds")
secret = vault.post("/secrets", json={"kind": "login", "name": "Test site", "origin": SITE,
                                      "fields": {"username": "ada", "password": "s3cret-Pa55"}}).json()["id"]
other = vault.post("/secrets", json={"kind": "login", "name": "Other", "origin": "https://example.com",
                                     "fields": {"username": "x", "password": "other-pass"}}).json()["id"]
check(vault.post("/browser/fill", json={"secret": secret, "origin": SITE}).status_code == 401,
      "core's vault token cannot read sign-in values")

sid = hub.post("/sessions").json()["id"]
v = act(sid, action="navigate", url=SITE + "/")
check(v.get("title") == "Test site" and any(e["name"] == "My account" for e in v["elements"]), "page read")

v = act(sid, action="navigate", url=SITE + "/echo")
v2 = act(sid, action="type", ref=ref(v, "Secret"), text="typed")
check("password field" in (v2.get("error") or ""), "typing into a password field is refused")
v = act(sid, action="type", ref=ref(v, "Note"), text="hello note", submit=True)
check("note: hello note" in v.get("text", ""), "typing works")

v = act(sid, action="navigate", url=SITE + "/account")
check(v.get("login_form") is True and "Email or username" in str(v["elements"]), "redirected to step 1 of sign-in, seen as a sign-in form")
r = hub.post(f"/sessions/{sid}/login", json={"secret": other})
check(r.status_code != 200 and "cannot be used" in r.text, "a secret of another origin is refused")
before = stats()
r = hub.post(f"/sessions/{sid}/login", json={"secret": secret})
v = r.json()
check(v.get("filled") == ["username", "password"] and stats() == before, "sign-in waits for a code")
first_key = v["verification_key"]
wrong = list(SealedBox(PublicKey(bytes(first_key))).encrypt(b"invalid"))
v = hub.post(f"/sessions/{sid}/login", json={"secret": secret, "sealed_code": wrong}).json()
check(v.get("verification_key") and v["verification_key"] != first_key and stats() == before,
      "a rejected code needs a new challenge")
code = pyotp.TOTP("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ").now()
sealed = list(SealedBox(PublicKey(bytes(v["verification_key"]))).encrypt(code.encode()))
reply = {"secret": secret, "sealed_code": sealed}
r = hub.post(f"/sessions/{sid}/login", json=reply)
v = r.json()
check(hub.post(f"/sessions/{sid}/login", json=reply).status_code != 200, "cannot reuse the reply")
check(r.status_code == 200 and "Signed in as ada" in v.get("text", ""), f"signed in through 3 steps ({v.get('title')})")
check(stats() == before + 1, "the site saw one sign-in")
blob = r.text
check("s3cret-Pa55" not in blob and code not in blob, "no secret in the response")

# A vault-filled value is masked even when the page shows it back.
act(sid, action="navigate", url=SITE + "/echo")
r = hub.post(f"/sessions/{sid}/login", json={"secret": secret})
check(r.status_code == 200 and "secret: ••••" in r.json().get("text", "") and "s3cret" not in r.text,
      "a page echoing the password shows it masked")
v = act(sid, action="snapshot")
check("s3cret" not in str(v) and "secret: ••••" in v.get("text", ""), "and stays masked in later views")

v = act(sid, action="navigate", url=SITE + "/app")
check("App signed in" in v.get("text", ""), "localStorage set by the site works")
shot = hub.post(f"/sessions/{sid}/screenshot")
check(shot.status_code == 200 and len(shot.json()["jpeg_base64"]) > 1000, "screenshot")

hub.delete(f"/sessions/{sid}")
listed = vault.get("/secrets").json()
states = [s for s in listed if s["kind"] == "browser_state"]
check(len(states) == 1 and states[0]["origin"] == "https://docker.internal", f"state sealed per site ({[s['origin'] for s in states]})")

# Typed values the agent chose are its own; values from the vault are not.
sid = hub.post("/sessions").json()["id"]
before = stats()
v = act(sid, action="navigate", url=SITE + "/account")
check("Signed in as ada" in v.get("text", ""), "a new browser is signed in from the vault")
v = act(sid, action="navigate", url=SITE + "/app")
check("App signed in" in v.get("text", ""), "localStorage restored")
check(stats() == before, "no new sign-in was needed")

base = f'/sessions/{sid}'
lease = hub.post(base + '/handoff').raise_for_status().json()
check(lease['origin'] == SITE, 'handoff names the current site, not a model-supplied URL')
check(all(r.status_code == 400 for r in [hub.post(base + '/act', json={'action': 'snapshot'}),
      hub.post(base + '/screenshot'), hub.get(base + '/login_form'), hub.post(base + '/handoff'),
      hub.post(base + '/login', json={'secret': secret})]), 'agent actions and captures blocked during handoff')
private = PrivateKey.generate()
box = Box(private, PublicKey(bytes(lease['public_key'])))
viewer = base + '/viewer/' + str(uuid.uuid4())


def packet(seq, kind, origin=SITE, **fields):
    data = json.dumps(dict(seq=seq, origin=origin, type=kind, **fields)).encode()
    return dict(public_key=list(bytes(private.public_key)), ciphertext=base64.b64encode(box.encrypt(data)).decode())


first = packet(1, 'frame')
reply = hub.post(viewer, json=first).raise_for_status().json()
frame = json.loads(box.decrypt(base64.b64decode(reply['ciphertext'])))
check(frame['seq'] == 1 and len(frame['jpeg']) > 1000 and 'jpeg' not in reply, 'only viewer can read the frame')
check(hub.post(viewer, json=first).status_code == 400, 'replayed input refused')
check(hub.post(base + '/viewer/' + str(uuid.uuid4()), json=packet(2, 'frame')).status_code == 400,
      'second device cannot take over')
check(hub.post(viewer, json=packet(3, 'return')).json()['returned'], 'explicit handback')
check(hub.post(viewer, json=packet(4, 'frame')).status_code == 400 and
      'App signed in' in act(sid, action='snapshot')['text'], 'closed viewer rejected and agent can inspect the result')
hub.delete(f"/sessions/{sid}")

# Deleting the saved state signs the browser out.
vault.delete(f"/secrets/{states[0]['id']}")
sid = hub.post("/sessions").json()["id"]
v = act(sid, action="navigate", url=SITE + "/account")
check("Signed in as" not in v.get("text", ""), "deleting the saved state signs out")
hub.delete(f"/sessions/{sid}")

# Presets are offline, isolated from chat credentials and the user's typing.
url = 'https://fixture.invalid/catalog/'
sid = hub.post('/presets', json={'url': url, 'interact': True}).raise_for_status().json()['id']
base = '/sessions/' + sid
step = '/presets/' + sid
hub.post(step, json={'op':'open','url':url}).raise_for_status()
check(hub.post(base+'/login',json={'secret':secret}).status_code==403 and
      hub.post(base+'/act',json={'action':'snapshot'}).status_code==403, 'preset cannot reach chat login or actions')
check(hub.post(step,json={'op':'read','selector':'input','attribute':'value'}).is_error, 'preset cannot read input value')
check(hub.post(step,json={'op':'goto','url':'https://fixture.invalid/private'}).is_error, 'browser hub also enforces scope')
lease=hub.post(base+'/handoff').raise_for_status().json()
box=Box(private,PublicKey(bytes(lease['public_key'])))
viewer=base+'/viewer/'+str(uuid.uuid4())
origin=lease['origin']
check(hub.post(viewer,json=packet(1,'frame',origin)).is_success and hub.post(step,json={'op':'snapshot'}).is_error,'preset pauses for encrypted viewer')
check(hub.post(viewer,json=packet(2,'text',origin,text='test')).is_error,'public preset does not accept typed secrets')
check(hub.post(viewer,json=packet(3,'return',origin)).json().get('returned') and
      hub.post(step,json={'op':'read','selector':'span'}).json()=='12','preset resumes on explicit return')
hub.delete(base)
check(not any(s['kind']=='browser_state' for s in vault.get('/secrets').json() if 'fixture' in s['origin']), 'no saved preset state')

for s in (secret, other):
    vault.delete(f"/secrets/{s}")
print(f"{fails} failure(s)")
sys.exit(1 if fails else 0)
