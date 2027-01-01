# /// script
# requires-python = ">=3.11"
# dependencies = ["cryptography"]
# ///
"""Run cargo build -p unum-core && uv run scripts/mock_oidc.py.

Set UNUM_TEST_PG_ROOT to the test-only PostgreSQL 18 usr tree. Each scenario
uses one private database and a Vault key that survives server restarts.
For local UI testing, build app/build/web, then append --preview PORT mixed|oidc.
The preview automatically signs in one fake identity. Never expose it externally.
"""
import sys
from test_accounts import private_database
import base64, hashlib, json, os, re, secrets, socket, subprocess, tempfile, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlencode, urlsplit
from urllib.request import Request, urlopen, HTTPRedirectHandler, build_opener
from urllib.error import HTTPError, URLError
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import rsa, padding

ROOT = Path(__file__).resolve().parents[1]
SERVER = ROOT / (os.getenv('CARGO_TARGET_DIR') or 'target') / 'debug' / (
    'unum-server.exe' if os.name == 'nt' else 'unum-server')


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
        if self.path == '/models':
            self.send(dict(data=[dict(id='mock')]))
        elif self.path == '/jwks':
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
        claims = dict(iss=issuer, sub='owner', aud='unum', iat=now, exp=now+300, nonce=q['nonce'][0])
        claims.update(overrides)
        message = encode(dict(kid='mock', alg='RS256'))+'.'+encode(claims)
        signature = key.sign(message.encode(), padding.PKCS1v15(), hashes.SHA256())
        self.send(dict(token_type='Bearer', access_token='mock', id_token=message+'.'+b64(signature)))


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def call(path, data=None, expected=200, token=None, method=None):
    headers = {'Content-Type': 'application/json'}
    if token:
        headers['Authorization'] = 'Bearer '+token
    req = Request(origin+'/api/'+path, None if data is None else json.dumps(data).encode(), headers, method=method)
    try:
        res = urlopen(req, timeout=4)
    except HTTPError as e:
        res = e
    assert res.status == expected, (path, res.status, expected)
    return json.loads(res.read() or 'null')


def connected(request):
    """Adds a model connection checked by the same setup attempt."""
    proof = {k: request[k] for k in ('setup_code', 'setup_ticket') if k in request}
    draft = call('llm/connections/check', dict(setup=proof, connection=dict(
        kind='custom', base_url=issuer, protocol='chat', auth='none')))['draft_id']
    return dict(request, connection=dict(draft_id=draft, default_model='mock'))


def login(native=False, bound=False, decline=False):
    verifier = secrets.token_hex(32)
    start = call('auth/oidc/start', dict(native=native, device_name='mock', challenge=hashlib.sha256(verifier.encode()).hexdigest()))
    if signup_enabled or not call('status')['configured']:
        scopes = parse_qs(urlsplit(start['authorization_url']).query)['scope'][0].split()
        assert {'openid', 'email', 'profile'} <= set(scopes)
    req = dict(transaction_id=start['transaction_id'], verifier=verifier)
    assert call('auth/oidc/exchange', req)['status'] == 'pending'
    if native:
        html = urlopen(start['authorization_url']).read().decode()
        assert start['confirmation'] in html
        approval = re.search("value='([a-f0-9]+)'", html)[1]
        urlopen(origin+'/api/auth/oidc/'+('decline' if decline else 'approve'), urlencode(dict(approval=approval)).encode()).read()
    else:
        try:
            build_opener(NoRedirect).open(urlopen_redirect(start['authorization_url']))
        except HTTPError as e:
            assert e.code == 303, e.code
            req['code'] = e.headers['Location'].split('#oidc=')[1]
    call('auth/oidc/exchange', dict(req, verifier='wrong'), 403)
    result = call('auth/oidc/exchange', req, 403 if overrides and not bound else 200)
    call('auth/oidc/exchange', req, 403)
    return result


def urlopen_redirect(url):
    try:
        build_opener(NoRedirect).open(url)
    except HTTPError as e:
        assert e.code == 302
        return e.headers['Location']


def environment(mode, signup=False):
    global signup_enabled
    signup_enabled = signup
    env = dict({k: os.environ[k] for k in ('PATH','TEMP','TMP','TMPDIR','SYSTEMROOT') if k in os.environ}, CORE_LISTEN=origin.split('//')[1], CORE_PUBLIC_URL=origin, CORE_AUTH_MODE=mode,
               CORE_OIDC_CLIENT_ID='unum', CORE_OIDC_ISSUER=issuer,
               CORE_OIDC_CLIENT_SECRET_FILE=secret, CORE_SETUP_CODE='MOCK-CODE',
               CORE_WEB_DIR=str(ROOT / 'app/build/web'), CORE_DATA_DIR=tmp,
               **database_settings)
    env.pop("CORE_OIDC_AUTO_SIGNUP", None)
    if signup:
        env["CORE_OIDC_AUTO_SIGNUP"] = "true"
    return env


def run(mode, signup=False):
    env = environment(mode, signup)
    proc = subprocess.Popen([SERVER], env=env, stdout=subprocess.DEVNULL)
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
    owner_claims = dict(sub='first-admin', email='Owner@Example.test', email_verified=True, name='First Admin')
    server = ThreadingHTTPServer(('127.0.0.1', 0), Provider)
    issuer = 'http://127.0.0.1:'+str(server.server_port)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        origin = 'http://127.0.0.1:'+str(sock.getsockname()[1])
    with tempfile.TemporaryDirectory() as tmp, private_database() as (_, database_settings):
        secret = tmp+'/secret'
        Path(secret).write_text('mock', encoding='utf-8')
        setup = dict(email='admin@localhost.invalid', setup_code='MOCK-CODE', password='', device_name='mock')
        if '--preview' in sys.argv:
            with socket.socket() as check:
                check.bind(('127.0.0.1', int(sys.argv[2])))
            origin = 'http://127.0.0.1:'+sys.argv[2]
            overrides = owner_claims
            proc = run(sys.argv[3])
            try:
                proc.wait()
            finally:
                proc.terminate(); proc.wait()
            sys.exit()
        original = tmp, database_settings
        with tempfile.TemporaryDirectory() as tmp, private_database() as (_, database_settings):
            proc = run('password')
            try:
                local = call('setup', connected(dict(setup, password='mock-password')))['token']
                proc.terminate(); proc.wait()
                proc = run('mixed')
                call('sessions', token=local)
                call('auth/login', dict(email='admin@localhost.invalid', password='mock-password', device_name='test'))
                overrides = owner_claims
                login()  # Enabling OIDC on an existing server cannot take over a password account.
                overrides = {}
            finally:
                proc.terminate(); proc.wait()
        with tempfile.TemporaryDirectory() as tmp, private_database() as (_, database_settings):
            proc = run('mixed')
            try:
                call('setup', dict(setup, password='mock-password'), 403)
                overrides = owner_claims
                ticket = login(bound=True)['setup_ticket']
                admin = call('setup', connected(dict(setup, password='mock-password', setup_ticket=ticket)))['token']
                assert call('me', token=admin)['role'] == 'admin'
                call('auth/login', dict(email='owner@example.test', password='mock-password', device_name='test'), 401)
                proc.terminate(); proc.wait()
                proc = run('mixed')
                assert call('me', token=login(bound=True)['token'])['email'] == 'owner@example.test'
            finally:
                proc.terminate(); proc.wait()
        # Only a stopped-server operator may restore an unbound legacy
        # administrator. An account with a local password can have both methods.
        with tempfile.TemporaryDirectory() as tmp, private_database() as (_, database_settings):
            proc = run('password')
            try:
                old = call('setup', connected(dict(setup, password='mock-password')))['token']
                original_id = call('me', token=old)['id']
            finally:
                proc.terminate(); proc.wait()
            def restore(subject):
                return subprocess.run([SERVER, '--restore-legacy-oidc-admin'],
                    env=environment('mixed'), input=subject+'\n', encoding='utf-8', capture_output=True, timeout=10).returncode
            assert restore(owner_claims['sub']) == 0
            assert restore('replacement') != 0
            proc=run('mixed')
            try:
                call('me',token=old,expected=401)
                overrides=owner_claims
                restored=call('me',token=login(bound=True)['token'])
                assert restored['id']==original_id and restored['has_password'] and restored['has_oidc']
                fresh=call('auth/login',dict(email=setup['email'],password='mock-password',device_name='test'))
                assert call('me',token=fresh['token'])==restored
            finally:
                proc.terminate(); proc.wait()
        tmp, database_settings = original
        proc = run('oidc', signup=True)
        try:
            member_claims = dict(sub='second', email='Member@Example.Test', email_verified=True,
                                 name='Member', role='admin')
            overrides = member_claims
            earlier = login(bound=True)['setup_ticket']
            call('setup', dict(setup, setup_ticket=earlier, setup_code='WRONG'), 403)
            assert not call('status')['configured']
            overrides = {}
            call('auth/login', dict(email='admin@localhost.invalid', password='test',device_name='mock'), 403)
            call('setup', setup, 403)
            for overrides in [dict(sub='not-owner'),dict(aud='other'),dict(iss='other'),dict(exp=1),dict(nonce='other')]:
                login()
            overrides = {}
            overrides = dict(owner_claims, email_verified=False)
            login()
            overrides = owner_claims
            ticket = login(bound=True)['setup_ticket']
            call('setup/check', dict(setup_code='MOCK-CODE', setup_ticket=ticket))
            call('llm/connections/check', dict(setup=dict(setup_code='MOCK-CODE'), connection=dict(kind='server')), 403)
            ready = connected(dict(setup, setup_ticket=ticket))
            call('setup', dict(ready, setup_ticket=earlier), 410)  # Another attempt's connection.
            session = call('setup', ready)
            assert session['session']['auth_method'] == 'oidc'
            call('setup', dict(setup, setup_ticket=earlier), 409)
            profile = call('me', token=session['token'])
            assert profile['role'] == 'admin' and profile['email'] == 'owner@example.test'
            assert profile['display_name'] == 'First Admin'
            token = login(True, bound=True)['token']
            assert len(call('sessions', token=token)) == 2
            proc.terminate(); proc.wait()
            proc = run('oidc')
            overrides = member_claims
            login()  # Off by default, even with verified claims.
            local_request = dict(email='local@example.test', role='user', display_name='Local', password=secrets.token_hex())
            call('admin/users', local_request, 403, token=token)
            assert call('admin/users', token=token) == [profile]
            proc.terminate(); proc.wait()
            proc = run('mixed')
            local_user = call('admin/users', local_request, token=token)
            assert local_user['has_password'] and not local_user['has_oidc']
            assert profile['has_oidc'] and not profile['has_password']
            call('admin/users/'+local_user['id']+'/password-reset', {}, token=token)
            proc.terminate(); proc.wait()
            proc = run('oidc', signup=True)
            for overrides in [dict(sub='second'), dict(sub='second', email='member@example.test'),
                              dict(member_claims, email_verified=False), dict(member_claims, email='invalid'),
                              dict(member_claims, email='LOCAL@example.test'),
                              dict(member_claims, email='Owner@example.test')]:
                login()
            overrides = member_claims
            login(native=True, decline=True)
            assert len(call('admin/users', token=token)) == 2
            other = login(native=True, bound=True)['token']
            member = call('me', token=other)
            assert member['role'] == 'user' and member['email'] == 'member@example.test'
            assert member['display_name'] == 'Member'
            assert member['has_oidc'] and not member['has_password']
            call('admin/users/'+local_user['id']+'/password-reset', {}, 403, token=token)
            proc.terminate(); proc.wait()
            proc = run('mixed', signup=True)
            call('admin/users/'+member['id']+'/password-reset', {}, 403, token=token)
            call('auth/password', dict(current_password='',new_password=secrets.token_hex()),403,token=other)
            assert call('me',token=other) == member
            proc.terminate(); proc.wait()
            proc = run('oidc', signup=True)
            assert not call('settings/providers', token=other)['providers']
            call('admin/users', token=other, expected=403)
            overrides = dict(member_claims, sub='different')
            login()  # A second subject must not take over the same email.
            overrides = dict(member_claims, email='local@example.test', name='Changed')
            assert call('me', token=login(bound=True)['token']) == member
            assert len(call('admin/users', token=token)) == 3
            path = 'admin/users/'+member['id']
            call(path, dict(status='disabled'), token=token, method='PATCH')
            call('sessions', token=other, expected=401)
            login()
            call(path, dict(status='active'), token=token, method='PATCH')
            other = login(bound=True)['token']
            proc.terminate(); proc.wait()
            proc = run('oidc')
            assert call('me', token=other) == member
            overrides = dict(sub='second')
            assert call('me', token=login(bound=True)['token']) == member
            overrides = dict(member_claims, sub='new', email='new@example.test')
            login()
            overrides = {}
            proc.terminate(); proc.wait()
            proc = run('oidc')
            assert call('me', token=token) == profile
            assert call('me', token=other) == member
            print('First verified setup-code holder wins, mixed setup, OIDC setup, opt-in JIT, verified email, collisions, native approval, role, suspension, restart and replay checks passed')
        finally:
            proc.terminate(); proc.wait()
