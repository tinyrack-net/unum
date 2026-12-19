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
check(v.get("login_form") is True and "Email or username" in str(v["elements"]), "redirected to step 1 of sign-in, seen as a sign-in form")
r = hub.post(f"/sessions/{sid}/login", json={"secret": other})
check(r.status_code != 200 and "cannot be used" in r.text, "a secret of another origin is refused")
before = stats()
v = hub.post(f"/sessions/{sid}/login", json={"secret": secret}).json()
check(v.get("filled") == ["username"] and any(e["role"] == "password" for e in v["elements"]),
      "one step per call: the username, then the password page")
r = hub.post(f"/sessions/{sid}/login", json={"secret": secret, "fields": {"password": ref(v, "Sign in")}})
check(r.status_code != 200 and "not a password field" in r.text, "the password goes only into a password field")
v = hub.post(f"/sessions/{sid}/login", json={"secret": secret}).json()
check(v.get("filled") == ["password"] and stats() == before and not v.get("login_form"),
      "the code page has no hint and is not taken for a sign-in form")
field = ref(v, "Enter the 6 digits")
r = hub.post(f"/sessions/{sid}/code", json={"ref": ref(v, "Continue")})
check(r.status_code != 200, "a code goes only into a text field")
first = hub.post(f"/sessions/{sid}/code", json={"ref": field}).json()
check(first["origin"] == SITE, "the challenge names the page's origin")
r = hub.post(f"/sessions/{sid}/enter_code", json={"sealed_code": list(SealedBox(PublicKey(bytes(first["public_key"]))).encrypt(b"no!")), "submit": True})
check(r.status_code != 200 and stats() == before, "a malformed code is refused before typing")
first = hub.post(f"/sessions/{sid}/code", json={"ref": field}).json()
wrong = list(SealedBox(PublicKey(bytes(first["public_key"]))).encrypt(b"000000"))
v = hub.post(f"/sessions/{sid}/enter_code", json={"sealed_code": wrong, "submit": True}).json()
check("Enter the 6 digits" in str(v.get("elements")) and stats() == before, "a rejected code leaves the code page")
v = act(sid, action="snapshot")
challenge = hub.post(f"/sessions/{sid}/code", json={"ref": ref(v, "Enter the 6 digits")}).json()
check(challenge["public_key"] != first["public_key"], "every code has a fresh key")
code = pyotp.TOTP("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ").now()
reply = {"sealed_code": list(SealedBox(PublicKey(bytes(challenge["public_key"]))).encrypt(code.encode())), "submit": True}
r = hub.post(f"/sessions/{sid}/enter_code", json=reply)
v = r.json()
check(hub.post(f"/sessions/{sid}/enter_code", json=reply).status_code != 200, "cannot reuse the reply")
check(r.status_code == 200 and "Signed in as ada" in v.get("text", ""), f"signed in through 3 steps ({v.get('title')})")
check(stats() == before + 1, "the site saw one sign-in")
blob = r.text
check("s3cret-Pa55" not in blob and code not in blob, "no secret in the response")

# A code bound to a page is refused once the page changed.
v = act(sid, action="navigate", url=SITE + "/echo")
stale = hub.post(f"/sessions/{sid}/code", json={"ref": ref(v, "Note")}).json()
act(sid, action="navigate", url=SITE + "/")
r = hub.post(f"/sessions/{sid}/enter_code", json={"sealed_code": list(SealedBox(PublicKey(bytes(stale["public_key"]))).encrypt(b"123456"))})
check(r.status_code != 200, "a code is not typed after navigation")

# A vault-filled value is masked even when the page shows it back. The echo
# page marks nothing, so the caller names the field.
v = act(sid, action="navigate", url=SITE + "/echo")
r = hub.post(f"/sessions/{sid}/login", json={"secret": secret, "fields": {"password": ref(v, "Secret")}})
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
      hub.post(base + '/login', json={'secret': secret}), hub.post(base + '/code', json={'ref': 1})]),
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
hub.delete(f"/sessions/{sid}")

# Deleting the saved state signs the browser out.
vault.delete(f"/secrets/{states[0]['id']}")
sid = hub.post("/sessions").json()["id"]
v = act(sid, action="navigate", url=SITE + "/account")
check("Signed in as" not in v.get("text", ""), "deleting the saved state signs out")
hub.delete(f"/sessions/{sid}")

check(httpx.post(os.environ['BASE'] + '/api/presets', json={}).status_code != 200, 'no preset endpoint')

for s in (secret, other):
    vault.delete(f"/secrets/{s}")
print(f"{fails} failure(s)")
sys.exit(1 if fails else 0)
