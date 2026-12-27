#!/usr/bin/env python3
"""A small site for browser e2e tests (stdlib only).

    python3 scripts/browser_test_site.py --port 8810

Pages (http://127.0.0.1:8810 by default):

  /            public page with a link to /account
  /login       sign-in for user "ada" / password "s3cret-Pa55": username, then
               password, then a TOTP code (seed GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ).
               The code field carries no hint (no autocomplete, no "otp"
               name), so only the agent reading the page can find it.
  /choose      same, but after the password: a passkey page with
               "Try another way", then a list of ways to verify whose names
               match no keyword (one disabled), then the code or a phone
               prompt
  /account     needs the session cookie; shows "Signed in as ada" and saves a
               token in localStorage
  /app         client-side app: signed in only when localStorage has the token
  /lines       a native select that reloads its figures after a delay
  /echo        shows whatever was typed into its field (and its password
               field, to prove masking)
  /stats       JSON: how many sign-ins happened (to tell restored sessions
               from new sign-ins)
"""

import argparse
import base64
import hashlib
import hmac
import html
import http.server
import json
import secrets
import struct
import time
import urllib.parse

USER, PASSWORD, SEED = "ada", "s3cret-Pa55", "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
sessions: dict[str, str] = {}
pending: dict[str, str] = {}  # step cookie -> stage
stats = {"logins": 0}


def totp(seed: str, t: float | None = None) -> str:
    key = base64.b32decode(seed)
    msg = struct.pack(">Q", int((t or time.time()) // 30))
    h = hmac.new(key, msg, hashlib.sha1).digest()
    o = h[19] & 15
    return f"{(struct.unpack('>I', h[o:o + 4])[0] & 0x7FFFFFFF) % 1000000:06d}"


def page(title: str, body: str) -> bytes:
    return f"<!doctype html><title>{title}</title><body><h1>{title}</h1>{body}</body>".encode()


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def cookies(self):
        out = {}
        for part in (self.headers.get("cookie") or "").split(";"):
            if "=" in part:
                k, v = part.strip().split("=", 1)
                out[k] = v
        return out

    def send(self, body: bytes, status=200, headers=()):
        self.send_response(status)
        self.send_header("content-type", "text/html; charset=utf-8")
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def redirect(self, to, headers=()):
        self.send_response(303)
        self.send_header("location", to)
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()

    def user(self):
        return sessions.get(self.cookies().get("sid", ""))

    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path
        if path == "/":
            return self.send(page("Test site", '<p>Welcome.</p><a href="/account">My account</a>'))
        if path == '/workspace':
            return self.send(page('Workspace', '<a href="/sample">Sample</a><a target="_blank" href="/app">Docs</a>'))
        if path == '/upload':
            return self.send(page('Upload', '<input type="file" onchange="document.body.innerText=this.files[0].size+String.fromCharCode(32)+this.files[0].name">'))
        if path == '/sample':
            return self.send(b'fixture')
        if path == "/stats":
            self.send_response(200)
            self.send_header("content-type", "application/json")
            self.end_headers()
            return self.wfile.write(json.dumps(stats).encode())
        if path == "/registry":
            return self.send(page("Registry", """<button>Update</button>
              <section><h2>Amber</h2><div class=pick>Select</div></section>
              <section><h2>Blue</h2><div class=pick>Select</div></section>
              <script>document.addEventListener('click', e=>{
                if(e.target.matches('.pick')) document.body.innerText='Selected '+e.target.previousElementSibling.textContent;
                if(e.target.matches('button')) document.body.insertAdjacentHTML('beforeend','<section><h2>Green</h2><div class=pick>Select</div></section>');
              })</script>"""))
        if path == "/lines":
            # Shows zeros until the chosen line has loaded, like many dashboards.
            return self.send(page("Lines", '''<select><option value=a>Line 1</option><option value=b>Line 2</option>
              <option value=c disabled>Line 3</option></select><p id=usage></p><p id=state></p><script>
              const pick = document.querySelector('select');
              function load() {
                usage.textContent = 'Used 0 GB'; state.textContent = 'Loading';
                setTimeout(() => { usage.textContent = 'Used '+(pick.value==='b' ? 7 : 3)+' GB'; state.textContent = ''; }, 1200);
              }
              pick.addEventListener('change', load); load();
            </script>'''))
        if path == "/custom":
            return self.send(page("Custom", '''<div id="host"></div><script>
              const root = document.querySelector('#host').attachShadow({mode:'open'});
              root.innerHTML = '<div role="textbox" contenteditable="true" aria-label="Private"></div>' +
                Array.from({length:6}, (_, i) => '<input maxlength="1" aria-label="Box '+i+'">').join('') +
                '<button>Check</button>';
              root.querySelector('button').onclick = () => {
                const digits = [...root.querySelectorAll('input')].map(x=>x.value).join('');
                document.body.innerText = digits==='012345' && root.querySelector('div').innerText==='test42' ? 'Accepted' : 'Rejected';
              };
            </script>'''))
        if path == "/choose":
            return self.redirect("/login", [("set-cookie", "choose=1; Path=/; HttpOnly")])
        if path == "/login":
            stage = pending.get(self.cookies().get("step", ""), "user")
            if stage == "user":
                form = ('<form method=post><label for=u>Email or username</label>'
                        '<input id=u name=username autocomplete=username>'
                        '<button type=submit>Next</button></form>')
            elif stage == "password":
                form = ('<form method=post><label for=p>Password</label>'
                        '<input id=p name=password type=password autocomplete=current-password>'
                        '<button type=submit>Sign in</button></form>')
            elif stage == "passkey":
                form = ('<p>Use your passkey to continue.</p><form method=post>'
                        '<button name=method value=another>Try another way</button></form>')
            elif stage == "choose":
                form = ('<p>Pick one:</p><form method=post>'
                        '<button name=method value=app>Acme Guard 앱</button>'
                        '<button name=method value=phone>Approve on your Watch</button>'
                        '<button disabled>Carrier pigeon</button></form>')
            elif stage == "phone":
                form = '<p>Waiting for approval</p>'
            else:
                form = ('<form method=post><label for=c>Enter the 6 digits</label>'
                        '<input id=c name=k>'
                        '<button type=submit>Continue</button></form>')
            return self.send(page("Sign in", form))
        if path == "/account":
            u = self.user()
            if not u:
                return self.redirect("/login")
            return self.send(page("Account", f"<p>Signed in as {html.escape(u)}</p>"
                                  "<script>localStorage.setItem('app_token','tok-'+Date.now())</script>"
                                  '<a href="/app">Open app</a>'))
        if path == "/help":
            return self.send(page("Human help", '''<main>
              <form onsubmit="event.preventDefault();if(this.elements[0].value==='hand-off-test')document.body.innerText='Step completed'">
              <label style="position:fixed;top:40%;left:40%">Test input <input style="position:fixed;top:45%;left:40%;width:20%;height:10%" type=password autocomplete=off></label>
              <button style="position:fixed;left:40%;top:65%;width:20%;height:10%">Confirm</button></form></main>'''))
        if path == "/direct":
            return self.send(page("Direct", '''<meta name=viewport content="width=device-width">
              <style>body{margin:0;font:16px sans-serif}h1{display:none}input,textarea,a,#pad{position:absolute;left:10%;width:80%;box-sizing:border-box}
              #q{top:10%;height:8%}#p{top:22%;height:8%}#t{top:34%;height:10%}a{top:48%;height:6%}#pad{top:58%;height:20%;background:#cde}
              #box{position:absolute;top:80%;left:10%;width:80%;height:15%;overflow:auto;background:#eee}</style>
              <input id=q aria-label=Search><input id=p type=password aria-label=Pass><textarea id=t aria-label=Memo></textarea>
              <a href="/echo">Next page</a><div id=pad>pad</div><div id=box><div style="height:3000px">inner</div></div>
              <div style="height:4000px"></div><p id=log></p>
              <script>const seen=new Set();const show=()=>log.textContent='log '+[...seen].join(' ')+' q='+q.value+' t='+t.value.replaceAll('\\n','/')+' len='+p.value.length;
              for(const k of ['click','dblclick','contextmenu','touchstart','mousemove'])pad.addEventListener(k,e=>{seen.add(k);show()});
              box.onscroll=()=>{seen.add('inner');show()};onscroll=()=>{seen.add('outer');show()};oninput=show;
              onkeydown=e=>{if(e.key==='Escape'){seen.add('esc');show()}};show()</script>'''))
        if path == "/app":
            return self.send(page("App", "<p id=s>checking</p><script>document.getElementById('s').textContent="
                                  "localStorage.getItem('app_token')?'App signed in':'App signed out'</script>"))
        if path == "/echo":
            return self.send(page("Echo", '<form method=post><input name=note aria-label=Note>'
                                  '<input name=pw type=password aria-label=Secret><button>Send</button></form>'))
        self.send(page("Not found", ""), 404)

    def do_POST(self):
        path = urllib.parse.urlparse(self.path).path
        n = int(self.headers.get("content-length") or 0)
        form = {k: v[0] for k, v in urllib.parse.parse_qs(self.rfile.read(n).decode()).items()}
        if path == "/echo":
            # Echoes both fields: the page text would leak a typed secret
            # unless browser-hub masks it.
            return self.send(page("Echo", f"<p>note: {html.escape(form.get('note', ''))}</p>"
                                  f"<p>secret: {html.escape(form.get('pw', ''))}</p>"))
        if path != "/login":
            return self.send(page("Not found", ""), 404)
        step = self.cookies().get("step") or secrets.token_hex(8)
        stage = pending.get(step, "user")
        if stage == "user":
            if form.get("username") != USER:
                return self.send(page("Sign in", "<p>Unknown user</p><a href=/login>Back</a>"), 401)
            pending[step] = "password"
            return self.redirect("/login", [("set-cookie", f"step={step}; Path=/; HttpOnly")])
        if stage == "password":
            if form.get("password") != PASSWORD:
                pending.pop(step, None)
                return self.send(page("Sign in", "<p>Wrong password</p><a href=/login>Back</a>"), 401)
            pending[step] = "passkey" if self.cookies().get("choose") else "otp"
            return self.redirect("/login")
        if stage == "passkey":
            pending[step] = "choose"
            return self.redirect("/login")
        if stage == "choose":
            pending[step] = "phone" if form.get("method") == "phone" else "otp"
            return self.redirect("/login")
        ok = form.get("k") in {totp(SEED, time.time() + d) for d in (-30, 0, 30)}
        if not ok:
            return self.redirect("/login")
        pending.pop(step, None)
        sid = secrets.token_hex(16)
        sessions[sid] = USER
        stats["logins"] += 1
        # Session cookie with a long expiry, as most sites do.
        self.redirect("/account", [("set-cookie", f"sid={sid}; Path=/; HttpOnly; Max-Age=86400"),
                                   ("set-cookie", "step=; Path=/; Max-Age=0")])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", choices=("127.0.0.1", "0.0.0.0"), default="127.0.0.1")
    ap.add_argument("--port", type=int, default=8810)
    a = ap.parse_args()
    srv = http.server.ThreadingHTTPServer((a.host, a.port), H)
    print(srv.server_port, flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
