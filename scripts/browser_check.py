#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["httpx", "pynacl", "pyotp"]
# ///
"""Checks the browser and Vault modules using a disposable local fixture.

* a page opens and is read as text and elements
* typing into a password field is refused; text typed into the echo page is
  shown, a vault-filled password never is
* sign-in fills one step per call (username, then password); a code goes
  only into the field the caller picked, sealed to a key that never leaves
  browser-hub; the values never appear in any response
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

from module_check import client
SITE = os.environ["TEST_SITE_URL"]
hub = vault = client()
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


stats = lambda: httpx.get(os.environ["TEST_SITE_LOCAL"] + "/stats").json()["logins"]  # noqa: E731

check(vault.post("/secrets", json={"kind": "login", "name": "Legacy", "origin": SITE,
                                  "fields": {"totp": "not-a-code"}}).status_code == 400,
      "the vault rejects new login seeds")
secret = vault.post("/secrets", json={"kind": "login", "name": "Test site", "origin": SITE,
                                      "fields": {"username": "ada", "password": "s3cret-Pa55"}}).json()["id"]
other = vault.post("/secrets", json={"kind": "login", "name": "Other", "origin": "https://example.com",
                                     "fields": {"username": "x", "password": "other-pass"}}).json()["id"]
check(httpx.post(os.environ["BASE"] + "/api/vault/browser/fill").status_code != 200,
      "no public endpoint for browser fill")
sid = hub.post("/sessions").json()["id"]
v = act(sid, action="navigate", url=SITE + "/")
check(v.get("title") == "Test site" and any(e["name"] == "My account" for e in v["elements"]), "page read")

peer = hub.post("/sessions").raise_for_status().json()["id"]
act(peer, action="navigate", url=SITE + "/echo")
check(act(sid, action="snapshot").get("url") == v.get("url") and bool(v.get("url")),
      "two simultaneous sessions own independent pages")
hub.delete(f"/sessions/{peer}").raise_for_status()
v = act(sid, action="navigate", url=SITE + "/echo")
v2 = act(sid, action="type", ref=ref(v, "Secret"), text="typed")
check("password or code field" in (v2.get("error") or ""), "typing into a password field is refused")
v = act(sid, action="type", ref=ref(v, "Note"), text="hello note", submit=True)
check("note: hello note" in v.get("text", ""), "typing works")

v = act(sid, action="navigate", url=SITE + "/account")
base = f"/sessions/{sid}"


def fill(view, label, field, key=secret):
    return hub.post(base + '/fill', json={'ref': ref(view, label), 'field': field, 'secret': key})


def challenge(view, *labels):
    return hub.post(base + '/code', json={'refs': [ref(view, label) for label in labels]})


def sealed(prompt, text):
    return {'sealed_code': list(SealedBox(PublicKey(bytes(prompt['public_key']))).encrypt(text.encode()))}


def click(view, name):
    return act(sid, action='click', ref=ref(view, name))


r = fill(v, 'Email', 'username', other)
check(r.status_code != 200 and 'cannot be used' in r.text, 'a secret of another origin is refused')
check(fill(v, 'Email', 'password').status_code == 400, 'password requires a password field')
before = stats()
v = fill(v, 'Email', 'username').raise_for_status().json()
check('ada' not in str(v) and ref(v, 'Next'), 'username filled privately without submission')
v = click(v, 'Next')
v = fill(v, 'Password', 'password').raise_for_status().json()
check('s3cret' not in str(v) and hub.post(base+'/screenshot').status_code == 400, 'no screenshot during private input')
v = click(v, 'Sign in')
check(challenge(v, 'Continue').status_code == 400, 'a code requires an editable target')
first = challenge(v, 'Enter the 6 digits').raise_for_status().json()
check(first['origin'] == SITE, 'challenge bound to origin')
check(hub.post(base+'/enter_code', json=sealed(first,'no!')).status_code == 400, 'malformed code refused')
first = challenge(v, 'Enter the 6 digits').json()
v = hub.post(base+'/enter_code', json=sealed(first,'abcdef')).raise_for_status().json()
v = click(v, 'Continue')
check(stats() == before, 'site rejected wrong code')
second = challenge(v, 'Enter the 6 digits').json()
check(first['public_key'] != second['public_key'], 'fresh challenge')
code = pyotp.TOTP('GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ').now()
reply = sealed(second, code)
v = hub.post(base+'/enter_code', json=reply).raise_for_status().json()
check(code not in str(v) and stats() == before, 'private code without automatic submission')
check(hub.post(base+'/enter_code', json=reply).status_code == 400, 'no replay')
v = click(v, 'Continue')
check('Signed in as ••••' in v['text'] and stats() == before+1, 'signed in once with masked username')

v = act(sid, action='navigate', url=SITE+'/custom')
prompt = challenge(v,'Private').raise_for_status().json()
v = hub.post(base+'/enter_code', json=sealed(prompt,'test42')).raise_for_status().json()
check('test42' not in str(v), 'editable content in shadow tree stays private')
prompt = challenge(v, *(f'Box {i}' for i in range(6))).raise_for_status().json()
v = hub.post(base+'/enter_code', json=sealed(prompt,'012345')).raise_for_status().json()
check('Accepted' in click(v,'Check')['text'], 'six separate fields in shadow tree, including leading zero')

v = act(sid, action='navigate', url=SITE+'/echo')
stale = challenge(v, 'Note').json()
act(sid, action='navigate', url=SITE+'/')
check(hub.post(base+'/enter_code', json=sealed(stale,'123456')).status_code == 400, 'navigation invalidates challenge')
v = act(sid, action='navigate', url=SITE+'/echo')
v = fill(v, 'Secret', 'password').raise_for_status().json()
v = click(v,'Send')
check('secret: ••••' in v['text'] and 's3cret' not in str(v),
      "a page echoing the password shows it masked")
v = act(sid, action="snapshot")
check("s3cret" not in str(v) and "secret: ••••" in v.get("text", ""), "and stays masked in later views")

v = act(sid, action="navigate", url=SITE + "/app")
check("App signed in" in v.get("text", ""), "localStorage set by the site works")
shot = hub.post(f"/sessions/{sid}/screenshot")
check(shot.status_code == 200 and len(shot.json()["jpeg_base64"]) > 1000, "screenshot")

hub.delete(f"/sessions/{sid}")
listed = vault.get("/secrets").json()
check({s['id'] for s in listed} == {secret, other}, 'Vault lists credentials only, not saved browser data')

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
      hub.post(base + '/screenshot'), hub.post(base + '/handoff'),
      hub.post(base + '/fill', json={'ref':1,'field':'password','secret': secret}), hub.post(base + '/code', json={'refs': [1]})]),
      'agent actions and captures blocked during handoff')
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
hub.post('/browser/reset').raise_for_status()
check(hub.post(base + '/act', json={'action': 'snapshot'}).status_code != 200, 'reset closes active session')
check(vault.get('/secrets').json() == listed, 'reset preserves credentials')
sid = hub.post("/sessions").json()["id"]
v = act(sid, action="navigate", url=SITE + "/account")
check("Signed in as" not in v.get("text", ""), "reset signs out")
v = act(sid, action="navigate", url=SITE + "/app")
check("App signed out" in v.get("text", ""), "reset clears localStorage")
hub.delete(f"/sessions/{sid}")

check(httpx.post(os.environ['BASE'] + '/api/presets', json={}).status_code != 200, 'no preset endpoint')

for s in (secret, other):
    vault.delete(f"/secrets/{s}")
print(f"{fails} failure(s)")
sys.exit(1 if fails else 0)
