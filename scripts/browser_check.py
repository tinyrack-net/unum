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
import time

import httpx
import pyotp
import base64
import json
import uuid
from nacl.public import Box, PrivateKey, PublicKey, SealedBox

from module_check import client
SITE = os.environ["TEST_SITE_URL"]
hub = vault = client(browser=True)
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

check(vault.post("/logins", json={"site": SITE, "entry": {"kind": "login", "name": "Legacy", "origins": [SITE],
                                  "fields": {"totp": "not-a-code"}}}).status_code == 400,
      "the vault rejects new login seeds")
secret = vault.post("/logins", json={"site": SITE, "entry": {"kind": "login", "name": "Test site", "origins": [SITE],
                                      "fields": {"username": "ada", "password": "s3cret-Pa55"}}}).json()["id"]
other = vault.post("/logins", json={"site": "https://example.com", "entry": {"kind": "login", "name": "Other", "origins": ["https://example.com"],
                                     "fields": {"username": "x", "password": "other-pass"}}}).json()["id"]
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
check(v2.get("error") == "plain field required", "typing into a password field is refused")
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


# Direct control: one sealed channel with independent frames and input.
class Direct:
    def __init__(self, lease, device):
        self.key = PrivateKey.generate()
        self.box = Box(self.key, PublicKey(bytes(lease['public_key'])))
        self.path, self.id = base + '/stream/' + device, str(uuid.uuid4())
        self.seq, self.origin, self.frames, self.page, self.events, self.end = 0, SITE, [], {}, [], None

    def seal(self, kind, **fields):
        self.seq += 1
        return bytes(self.box.encrypt(json.dumps(dict(seq=self.seq, origin=self.origin, type=kind, **fields)).encode()))

    def raw(self, *messages, wait=350, close=False):
        r = hub.post(self.path, json=dict(stream=self.id, send=[list(m) for m in messages], wait=wait, close=close))
        r = r.raise_for_status().json()
        for m in r['messages']:
            plain = self.box.decrypt(bytes(m))
            n = int.from_bytes(plain[:4], 'big')
            event = json.loads(plain[4:4 + n])
            self.events.append(event)
            if event['type'] == 'frame':
                self.frames.append((event, plain[4 + n:]))
            elif event['type'] == 'page':
                self.page, self.origin = event, event['origin'] or self.origin
        self.end = r['end']
        return self

    def open(self, width=400, height=700, scale=1, touch=False):
        hello = bytes(self.key.public_key) + self.seal('resize', width=width, height=height, scale=scale, touch=touch)
        return self.raw(hello, wait=900)

    def hand_back(self):
        start = len(self.events)
        self.send(('return', {}), wait=600)
        returned = self.end == {'returned': True}
        check(returned, 'control returns over the stream')
        if not returned:
            refused = any(e['type'] == 'return_refused' for e in self.events[start:])
            raise AssertionError('browser handback refused' if refused else 'browser handback incomplete')

    def send(self, *commands, **kw):
        # Acknowledge generously; the server never exceeds its frame window.
        acks = [self.seal('ack') for _ in range(2)]
        return self.raw(*acks, *(self.seal(k, **f) for k, f in commands), **kw)


def tap(x, y):
    return [('touch', dict(phase='down', points=[[x, y]])), ('touch', dict(phase='up', points=[]))]


def mouse(x, y, button='left', clicks=1):
    return [('pointer', dict(phase=p, x=x, y=y, button=button, clicks=clicks, modifiers=0)) for p in ('down', 'up')]


def text(value):
    return 'text', dict(text=value)


def key(value, modifiers=0):
    return 'key', dict(key=value, modifiers=modifiers)


act(sid, action='navigate', url=SITE + '/direct')
lease = hub.post(base + '/handoff').raise_for_status().json()
device = str(uuid.uuid4())
d = Direct(lease, device).open()
check(d.frames and d.frames[-1][1][:2] == b'\xff\xd8' and
      (d.frames[-1][0]['width'], d.frames[-1][0]['height']) == (400, 700), 'frames match the panel size')
check(d.page.get('origin') == SITE and not d.page['editable'], 'page state names the site')
d.send(wait=600)
quiet = len(d.frames)
d.send(wait=600)
check(len(d.frames) == quiet, 'a still page sends nothing')
d.send(*mouse(.5, .14), wait=500)
check(d.page['editable'] and not d.page['private'] and d.page['cursor'] == 'text' and
      abs(d.page['field'][0] - .1) < .02, 'a clicked field reports focus, cursor and position')
d.send(*[text(c) for c in 'needle'], ('compose', dict(text='ㅎ')), ('compose', dict(text='하')),
       ('compose', dict(text='한')), text('한'), ('compose', dict(text='글')), text('글'), text('x'), key('Backspace'))
d.send(*mouse(.5, .39), text('one'), key('Enter'), text('two'))
check(d.page['multiline'], 'textarea is multiline')
d.send(*mouse(.5, .26), *[text(c) for c in 'pr1vate-pw'])
check(d.page['private'], 'password field is private')
d.send(('return', {}))
check(d.events[-1]['type'] == 'return_refused' or any(e['type'] == 'return_refused' for e in d.events),
      'a filled password keeps control with the user')
check(d.end is None, 'the refused return leaves the page open')
d.send(key('a', 2), key('Backspace'), key('Escape'))
d.send(*mouse(.5, .68), *mouse(.5, .68, clicks=2), *mouse(.5, .68, 'right'))
d.send(('wheel', dict(x=.5, y=.88, dx=0, dy=200, modifiers=0)))
d.send(('wheel', dict(x=.5, y=.68, dx=0, dy=60, modifiers=0)))
wrong = d.origin
d.origin = 'https://elsewhere.example'
d.send(*mouse(.5, .14), text('LEAK'))
d.origin = wrong
stolen = Direct(lease, str(uuid.uuid4())).open()
check('another device' in (stolen.end or {}).get('error', ''), 'another device cannot take the stream')
again = Direct(lease, device).open(390, 700, 2, True)
check(again.frames and again.end is None, 'the same device reconnects at once')
again.send(wait=1500)
sharp = [f for e, f in again.frames if e['sharp']]
check(bool(sharp), 'a resting page is sharpened on dense screens')
settled = len(again.frames)
again.send(wait=2500)
check(again.frames[-1][0]['sharp'] and all(e['sharp'] for e, _ in again.frames[settled:]),
      'a resting page stays sharp instead of pulsing')
# Earlier steps scrolled the page; the targets below assume the top.
again.send(('wheel', dict(x=.5, y=.05, dx=0, dy=-2000, modifiers=0)), wait=700)
missed = 0
for i in range(60):
    # Typing changes the page; its capture follows about 220 ms later. Sweep
    # the next tap across that moment, acknowledging frames meanwhile.
    y, top = ((.14, .1), (.39, .34))[i % 2]
    # Keep the text short: the page prints it, and a long line would zoom it out.
    again.send(text('z') if i % 4 < 2 else key('Backspace'), wait=2)
    until = time.time() + .16 + i % 20 * .01
    while time.time() < until:
        again.send(wait=2)
    again.send(*tap(.5, y), wait=2)
    until = time.time() + .5
    hit = False
    while not hit and time.time() < until:
        again.send(wait=10)
        hit = bool(again.page['field']) and abs(again.page['field'][0] - top) < .02
    missed += not hit
check(missed == 0, f'taps during sharpening hit their target ({missed} of 60 missed)')
d.send(*mouse(.5, .5))
check('elsewhere' in (d.end or {}).get('error', ''), 'the older connection stops')
again.send(*tap(.5, .6))
check(hub.post(base + '/act', json={'action': 'snapshot'}).status_code == 400, 'agent stays locked out while streaming')
# Viewer typing protects every edited field, not only password inputs.
start = len(again.events)
again.send(('return', {}), wait=600)
check(again.end is None and any(e['type'] == 'return_refused' for e in again.events[start:]),
      'edited text fields keep control with the user after clearing the password')
for y in (.14, .39):
    again.send(*tap(.5, y), key('a', 2), key('Backspace'))
again.send(*tap(.5, .6))
again.hand_back()
v = act(sid, action='snapshot')
log = next((l for l in v['text'].split('\n') if l.startswith('log ')), v['text'])
check('needle' not in str(v) and '한글' not in log and 'pr1vate' not in str(v),
      'typed text stays masked for the agent, even sent one character at a time')
check(all(w in log for w in ['click', 'dblclick', 'contextmenu', 'touchstart', 'inner', 'outer', 'esc', 'len=0']),
      f'mouse, touch, nested scroll and keys reach the page ({log})')
check('LEAK' not in log, 'input for another site is dropped')
check(hub.post(base + '/screenshot').status_code == 400, 'no agent screenshot after private typing')

# Submit before handback so the new document actually echoes viewer input.
act(sid, action='navigate', url=SITE + '/echo')
echo = Direct(hub.post(base + '/handoff').raise_for_status().json(), device).open()
echo.send(key('Tab'), *[text(c) for c in 'viewerprobe'], key('Enter'), wait=700)
echo.hand_back()
v = act(sid, action='snapshot')
check('note: ••••' in v['text'] and 'viewerprobe' not in str(v), 'viewer typing stays masked after submission')

# /help has no viewport meta tag. Chromium fits a desktop layout into the
# phone; the password field is centered in the visible picture, not at 195x350 CSS pixels.
act(sid, action='navigate', url=SITE + '/help')
lease = hub.post(base + '/handoff').raise_for_status().json()
wide = Direct(lease, device).open(390, 700, 2, True)
wide.send(*tap(.5, .5), wait=700)
check(wide.page.get('private'), 'a touch hits the visible field on a scaled-down desktop page')
wide.hand_back()

act(sid, action='navigate', url=SITE + '/direct')
lease = hub.post(base + '/handoff').raise_for_status().json()
n = Direct(lease, device).open()
n.send(*mouse(.5, .51), wait=700)
n.send(('back', {}), wait=700)
n.send(('forward', {}), wait=700)
n.raw(close=True)
check(n.end == {'returned': False}, 'leaving the viewer does not return control')
check(hub.post(base + '/act', json={'action': 'snapshot'}).status_code == 400, 'the page stays paused')
m = Direct(lease, device).open()
m.hand_back()
v = act(sid, action='snapshot')
check(v['url'].endswith('/echo'), 'links, back and forward work')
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
