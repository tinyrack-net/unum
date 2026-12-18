# /// script
# requires-python = ">=3.11"
# dependencies = ["cryptography"]
# ///
"""Run cargo build -p agent-core && uv run scripts/mock_oidc.py.

Use OIDC_TEST_DATABASE_URL only with a fresh disposable test database.
For local UI testing, build app/build/web, then append --preview PORT mixed|oidc.
The preview automatically signs in one fake identity. Never expose it externally.
"""
import sys
import base64, hashlib, json, os, re, secrets, socket, subprocess, tempfile, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlencode, urlsplit
from urllib.request import Request, urlopen, HTTPRedirectHandler, build_opener
from urllib.error import HTTPError, URLError
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import rsa, padding


def b64(data):
    return base64.urlsafe_b64encode(data).decode().rstrip('=')


def encode(obj):
    return b64(json.dumps(obj).encode())


class Provider(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, body):
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        self.wfile.write(json.dumps(body).encode())

    def do_GET(self):
        if self.path == '/jwks':
            n = key.public_key().public_numbers().n
            self.send(dict(keys=[dict(kid='mock', kty='RSA', alg='RS256', use='sig', e='AQAB', n=b64(n.to_bytes(256, 'big')))]))
        elif self.path == '/.well-known/openid-configuration':
            self.send(dict(issuer=issuer, authorization_endpoint=issuer+'/authorize', token_endpoint=issuer+'/token',
                           jwks_uri=issuer+'/jwks', response_types_supported=['code'], subject_types_supported=['public'],
                           id_token_signing_alg_values_supported=['RS256']))
        else:
            assert self.path.startswith('/authorize?')
            q = parse_qs(urlsplit(self.path).query)
            code = secrets.token_hex(32)
            codes[code] = q
            self.send_response(302)
            self.send_header('Location', q['redirect_uri'][0]+'?'+urlencode(dict(code=code, state=q['state'][0])))
            self.end_headers()

    def do_POST(self):
        body = parse_qs(self.rfile.read(int(self.headers['Content-Length'])).decode())
        q = codes.pop(body['code'][0])
        assert b64(hashlib.sha256(body['code_verifier'][0].encode()).digest()) == q['code_challenge'][0]
        now = int(time.time())
        claims = dict(iss=issuer, sub='owner', aud='agent', iat=now, exp=now+300, nonce=q['nonce'][0])
        claims.update(overrides)
        message = encode(dict(kid='mock', alg='RS256'))+'.'+encode(claims)
        signature = key.sign(message.encode(), padding.PKCS1v15(), hashes.SHA256())
        self.send(dict(token_type='Bearer', access_token='mock', id_token=message+'.'+b64(signature)))


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def call(path, data=None, expected=200, token=None):
    headers = {'Content-Type': 'application/json'}
    if token:
        headers['Authorization'] = 'Bearer '+token
    req = Request(origin+'/api/'+path, None if data is None else json.dumps(data).encode(), headers)
    try:
        res = urlopen(req, timeout=4)
    except HTTPError as e:
        res = e
    assert res.status == expected, (path, res.status, res.read())
    return json.loads(res.read() or 'null')


def login(native=False):
    verifier = secrets.token_hex(32)
    start = call('auth/oidc/start', dict(native=native, device_name='mock', challenge=hashlib.sha256(verifier.encode()).hexdigest()))
    req = dict(transaction_id=start['transaction_id'], verifier=verifier)
    assert call('auth/oidc/exchange', req)['status'] == 'pending'
    if native:
        html = urlopen(start['authorization_url']).read().decode()
        assert start['confirmation'] in html
        approval = re.search("value='([a-f0-9]+)'", html)[1]
        urlopen(origin+'/api/auth/oidc/approve', urlencode(dict(approval=approval)).encode()).read()
    else:
        try:
            build_opener(NoRedirect).open(urlopen_redirect(start['authorization_url']))
        except HTTPError as e:
            assert e.code == 303, e.code
            req['code'] = e.headers['Location'].split('#oidc=')[1]
    call('auth/oidc/exchange', dict(req, verifier='wrong'), 403)
    result = call('auth/oidc/exchange', req, 403 if overrides else 200)
    call('auth/oidc/exchange', req, 403)
    return result


def urlopen_redirect(url):
    try:
        build_opener(NoRedirect).open(url)
    except HTTPError as e:
        assert e.code == 302
        return e.headers['Location']


def run(mode, subject='owner'):
    env = dict(os.environ, CORE_LISTEN=origin.split('//')[1], CORE_PUBLIC_URL=origin, CORE_AUTH_MODE=mode,
               CORE_OIDC_CLIENT_ID='agent', CORE_OIDC_ALLOWED_SUBJECT=subject, CORE_OIDC_ISSUER=issuer,
               CORE_OIDC_CLIENT_SECRET_FILE=secret, CORE_SETUP_CODE='MOCK-CODE', HUB_API_TOKEN='mock',
               VAULT_API_TOKEN='mock', CORE_WEB_DIR='app/build/web', CORE_DATA_DIR=tmp, DATABASE_URL=os.getenv('OIDC_TEST_DATABASE_URL', 'sqlite://'+tmp+'/test.db'))
    proc = subprocess.Popen(['target/debug/agent-core'], env=env, stdout=subprocess.DEVNULL)
    for _ in range(100):
        assert proc.poll() is None, 'core exited'
        try:
            assert call('status')['auth']['mode'] == mode
            return proc
        except URLError:
            time.sleep(.03)
    proc.kill()
    raise RuntimeError('core unavailable')


if __name__ == '__main__':
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    codes, overrides = {}, {}
    server = ThreadingHTTPServer(('127.0.0.1', 0), Provider)
    issuer = 'http://127.0.0.1:'+str(server.server_port)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        origin = 'http://127.0.0.1:'+str(sock.getsockname()[1])
    with tempfile.TemporaryDirectory() as tmp:
        secret = tmp+'/secret'
        Path(secret).write_text('mock')
        setup = dict(setup_code='MOCK-CODE', password='', device_name='mock', llm=dict(base_url=issuer, model='mock'))
        if '--preview' in sys.argv:
            with socket.socket() as check:
                check.bind(('127.0.0.1', int(sys.argv[2])))
            origin = 'http://127.0.0.1:'+sys.argv[2]
            proc = run('mixed')
            try:
                call('setup', dict(setup, password='00000000'))
                if sys.argv[3] == 'oidc':
                    proc.terminate(); proc.wait()
                    proc = run('oidc')
                proc.wait()
            finally:
                proc.terminate(); proc.wait()
            sys.exit()
        if not os.getenv('OIDC_TEST_DATABASE_URL'):
            original = tmp
            with tempfile.TemporaryDirectory() as tmp:
                proc = run('password')
                try:
                    local = call('setup', dict(setup, password='mock-password'))['token']
                    proc.terminate(); proc.wait()
                    proc = run('mixed')
                    call('sessions', token=local)
                    call('auth/login', dict(password='mock-password', device_name='test'))
                    sso = login()['token']
                    proc.terminate(); proc.wait()
                    proc = run('oidc')
                    call('sessions', token=local, expected=401)
                    assert len(call('sessions', token=sso)) == 1
                    call('auth/login', dict(password='mock-password', device_name='test'), 403)
                    proc.terminate(); proc.wait()
                    proc = run('password')
                    call('sessions', token=sso, expected=401)
                    call('auth/login', dict(password='mock-password', device_name='test'))
                finally:
                    proc.terminate(); proc.wait()
            tmp = original
        proc = run('oidc')
        try:
            call('auth/login', dict(password='test',device_name='mock'), 403)
            call('setup', setup, 403)
            for overrides in [dict(sub='not-owner'),dict(aud='other'),dict(iss='other'),dict(exp=1),dict(nonce='other')]:
                login()
            overrides = {}
            ticket = login()['setup_ticket']
            session = call('setup', dict(setup, setup_ticket=ticket))
            assert session['session']['auth_method'] == 'oidc'
            token = login(True)['token']
            assert len(call('sessions', token=token)) == 2
            proc.terminate(); proc.wait()
            proc = run('oidc', 'new-owner')
            call('sessions', token=token, expected=401)
            print('OIDC setup, identity checks, native approval, replay prevention and session invalidation passed')
        finally:
            proc.terminate(); proc.wait()
