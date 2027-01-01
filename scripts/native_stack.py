"""Disposable loopback services for native integration leaves."""

import http.client
import os
import re
import signal
import subprocess
import sys
import tempfile
import threading
from contextlib import ExitStack, contextmanager, suppress
from functools import partial
from http.server import SimpleHTTPRequestHandler
from pathlib import Path
from typing import BinaryIO
from urllib.parse import urlencode

from integration_resources import STATIC, Resources, requirements
from loopback_http import ThreadingHTTPServer

HOST = '127.0.0.1'
SCRIPTS = Path(__file__).resolve().parent
SYSTEM = {'SYSTEMROOT', 'WINDIR', 'SYSTEMDRIVE', 'COMSPEC', 'PATHEXT', 'PATH'}
TOOLS = {'CARGO_TARGET_DIR', 'CARGO_HOME', 'RUSTUP_HOME', 'PUB_CACHE',
         'FLUTTER_ROOT', 'UNUM_FLUTTER_ROOT', 'JAVA_HOME', 'ANDROID_HOME', 'ANDROID_SDK_ROOT',
         'UV_CACHE_DIR', 'UV_PYTHON_INSTALL_DIR', 'UV_PYTHON', 'UV_OFFLINE', 'UV_LINK_MODE',
         'PLAYWRIGHT_BROWSERS_PATH', 'DISPLAY', 'WAYLAND_DISPLAY', 'LANG', 'LC_ALL',
         'UNUM_TEST_SERVER', 'UNUM_TEST_WEB', 'UNUM_TEST_ROOT', 'UNUM_TEST_TRANSPORT',
         'UNUM_TEST_MODULE', 'UNUM_TEST_WSL_GUEST', 'CAPTURE_POD', 'GRADLE_USER_HOME',
         'PROGRAMDATA', 'PROGRAMFILES', 'PROGRAMFILES(X86)', 'PROGRAMW6432', 'PSMODULEPATH',
         'PROCESSOR_ARCHITECTURE', 'VSINSTALLDIR', 'FLUTTER_HOME', 'XAUTHORITY'}


def _environment(env, work):
    service = {k: v for k, v in env.items() if k.upper() in SYSTEM}
    for folder, keys in [('home', 'HOME USERPROFILE'), ('tmp', 'TMPDIR TMP TEMP'),
                         ('config', 'XDG_CONFIG_HOME APPDATA'), ('cache', 'XDG_CACHE_HOME'),
                         ('local', 'XDG_DATA_HOME LOCALAPPDATA')]:
        path = work / folder
        path.mkdir()
        service.update(dict.fromkeys(keys.split(), str(path)))
    service.update(NO_PROXY='127.0.0.1,localhost,::1', no_proxy='127.0.0.1,localhost,::1')
    child = {k: v for k, v in env.items() if k in TOOLS}
    child.update(service, PYTHONUNBUFFERED='1', PYTHONUTF8='1')
    # Moving HOME must not hide the installed browsers or force uv to redownload packages.
    home = Path(env.get('HOME') or env.get('USERPROFILE') or Path.home())
    child.setdefault('RUSTUP_HOME', str(home / '.rustup'))
    child.setdefault('CARGO_HOME', str(home / '.cargo'))
    child.setdefault('GRADLE_USER_HOME', str(home / '.gradle'))
    cache = Path(env.get('XDG_CACHE_HOME') or home / '.cache')
    browsers = cache
    if sys.platform == 'darwin':
        browsers = home / 'Library/Caches'
    elif os.name == 'nt':
        browsers = Path(env.get('LOCALAPPDATA') or home / 'AppData/Local')
        cache = browsers / 'uv'
    child.setdefault('PUB_CACHE', str(browsers / 'Pub/Cache' if os.name == 'nt' else home / '.pub-cache'))
    child.setdefault('UV_CACHE_DIR', str(cache / ('cache' if os.name == 'nt' else 'uv')))
    child.setdefault('PLAYWRIGHT_BROWSERS_PATH', str(browsers / 'ms-playwright'))
    # The Windows python.exe alias installs a runtime under LOCALAPPDATA and
    # registers it for the user. Never let uv discover it with a synthetic home.
    child.setdefault('UV_PYTHON', sys.executable)
    return service, child


def _postgres(env, ident):
    """One pre-provisioned PG18 fixture per leaf, never deployment DSNs.

    NATIVE_PG_ROOT/<ident>/port holds the explicit port. Use either a peer
    socket in that directory or loopback TLS (ca.pem, capsule.key and a
    per-role .password file). The fixture owner provisions the broker and
    retires the directory after use. Never recycle a partially migrated DB.
    """
    root = Path(env.get('NATIVE_PG_ROOT') or '')
    if not root.is_absolute():
        raise ValueError('native server requires an absolute, dedicated NATIVE_PG_ROOT')
    fixture = root / ident
    if not fixture.is_dir() or fixture.resolve().parent != root.resolve() or fixture.is_symlink():
        raise ValueError('missing dedicated native PostgreSQL fixture for this suite')
    def read_local(name):
        path = fixture / name
        try:
            if path.is_file() and not path.is_symlink():
                return path.read_bytes().rstrip(b'\r\n')
        except OSError:
            pass
        raise ValueError('incomplete native PostgreSQL fixture')

    port = read_local('port').decode('ascii', errors='replace')
    if not re.fullmatch(r'[1-9][0-9]{0,4}', port) or int(port) > 65535:
        raise ValueError('invalid native PostgreSQL fixture port')
    settings = {}
    peer = (fixture / f'.s.PGSQL.{port}').is_socket()
    if peer:
        host = 'localhost'
        query = urlencode(dict(host=str(fixture), sslmode='disable'))
    else:
        host = HOST
        ca, key = fixture / 'ca.pem', fixture / 'capsule.key'
        if ca.is_symlink() or key.is_symlink() or not ca.is_file() or not key.is_file() or key.stat().st_size != 32:
            raise ValueError('expected dedicated PostgreSQL peer socket or loopback TLS fixture')
        query = urlencode(dict(sslmode='verify-full', sslrootcert=str(ca)))
        settings['CAPSULE_DB_KEY_FILE'] = str(key)
    for name, role in [('DATABASE_URL', 'core'), ('HUB_DATABASE_URL', 'hub'), ('VAULT_DATABASE_URL', 'vault')]:
        login = role
        if not peer:
            password = read_local(f'{role}.password')
            if not re.fullmatch(rb'[a-zA-Z0-9_-]+', password):
                raise ValueError('expected URL-safe native fixture password')
            login += ':' + password.decode('ascii')
        settings[name] = f'postgres://{login}@{host}:{port}/{role}?{query}'
    # Atomically claim even across concurrent worktrees. Never reset on failure.
    (fixture / 'claimed').mkdir(mode=0o700)
    return settings


def _signal_group(proc, sig):
    try:
        os.killpg(proc.pid, sig)
    except ProcessLookupError:
        pass
    except PermissionError:
        # macOS reports EPERM, not ESRCH, when only zombies remain in the group.
        if proc.poll() is None:
            raise


def _stop(proc):
    # Include disposable runtime workers, not any other run's processes.
    if os.name == 'posix':
        _signal_group(proc, signal.SIGTERM)
    elif proc.poll() is None:
        kill = Path(os.environ['SystemRoot']) / 'System32' / 'taskkill.exe'
        with suppress(OSError, subprocess.TimeoutExpired):
            subprocess.run([str(kill), '/PID', str(proc.pid), '/T', '/F'], timeout=5,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if proc.poll() is None:
            proc.terminate()
    try:
        proc.wait(timeout=3)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
    if os.name == 'posix':
        _signal_group(proc, signal.SIGKILL)


def _start(cleanup, work, env, label, argv, *, server=False):
    proc = subprocess.Popen(argv, cwd=work, env=env, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            start_new_session=os.name == 'posix')
    ready = threading.Event()
    port = None

    def drain():
        # Tracing includes the setup code. Never persist or echo raw lines, even on failure.
        nonlocal port
        try:
            for line in proc.stdout:
                if ready.is_set():
                    continue
                if server:
                    line = re.sub(rb'\x1b\[[0-9;]*m', b'', line)
                    match = re.search(rb'\bunum-server listening addr=127\.0\.0\.1:([0-9]{1,5})$', line.strip())
                    if not match:
                        continue
                else:
                    match = re.fullmatch(rb'([0-9]{1,5})', line.strip())
                if match and 0 < int(match[1]) <= 65535:
                    port = match[1].decode('ascii')
                ready.set()
        finally:
            ready.set()

    reader = threading.Thread(target=drain, daemon=True)

    def shutdown():
        _stop(proc)
        if reader.ident is not None:
            reader.join()
        proc.stdout.close()

    cleanup.callback(shutdown)
    reader.start()
    if not ready.wait(20 if server else 5) or not port or proc.poll() is not None:
        raise RuntimeError(f'{label} failed to announce a loopback port (exit {proc.poll()})')
    if server:
        conn = http.client.HTTPConnection(HOST, int(port), timeout=5)
        try:
            conn.request('GET', '/api/status')
            with conn.getresponse() as response:
                status = response.status
                response.read()
            if status != 200:
                raise RuntimeError('unum-server status check failed')
        finally:
            conn.close()
    return port


class _Web(SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send_head(self):
        path = Path(self.translate_path(self.path))
        if path.is_dir():
            path /= 'index.html'
        if not path.resolve().is_relative_to(self.directory) or not path.is_file():
            self.send_error(404)
            return None
        return super().send_head()


@contextmanager
def _static(web):
    with ThreadingHTTPServer((HOST, 0), partial(_Web, directory=str(web))) as httpd:
        worker = threading.Thread(target=httpd.serve_forever, args=(0.05,))
        worker.start()
        try:
            yield str(httpd.server_port)
        finally:
            httpd.shutdown()
            worker.join()


@contextmanager
def stack(name: str, ident: str, root: Path, env: dict, log: BinaryIO):
    """Keep only OUT and sanitized lifecycle messages after a suite exits."""
    spec = Resources(mock_llm=True) if name == 'mock-envd' else requirements(name)
    if name in {'browser', 'ui-browser', 'e2e'} or '*' in name or spec.external:
        raise ValueError(f'not a native service suite: {name}')
    if env.get('UNUM_TEST_TRANSPORT') != 'native' or not re.fullmatch(r'[\w-][\w.-]*', ident):
        raise ValueError('expected native transport and a local suite identifier')
    root, workspace = Path(root), Path(env['UNUM_TEST_ROOT'])
    if not root.is_absolute() or not workspace.is_absolute() or workspace.is_symlink():
        raise ValueError('expected absolute run and workspace paths')
    if spec.web:
        web = Path(env['UNUM_TEST_WEB'])
        if not web.is_absolute() or not (web / 'index.html').is_file():
            raise ValueError('expected an absolute Flutter web build')
        web = web.resolve()
    if name not in STATIC:
        binary = Path(env['UNUM_TEST_SERVER'])
        if not binary.is_absolute() or not binary.is_file():
            raise ValueError('expected an absolute server executable')
    out = root / f'{ident}.out'
    out.mkdir(mode=0o700)
    workspace.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=workspace, prefix=f'{ident}-') as tmp, ExitStack() as cleanup:
        work = Path(tmp)
        service, child = _environment(env, work)
        child['OUT'] = str(out)
        if name == 'desktop-linux':
            # Keep WebKit's D-Bus proxy sockets below sockaddr_un.sun_path.
            # XDG_RUNTIME_DIR must be short and private even in a deep checkout.
            runtime = cleanup.enter_context(tempfile.TemporaryDirectory(prefix='uvr-', dir='/tmp'))
            child.update(XDG_RUNTIME_DIR=runtime, TMPDIR=runtime, TMP=runtime, TEMP=runtime)
        if name == 'android':
            # adb's dedicated AVD identity and lock must use the original SDK
            # home, not a different synthetic home in every test invocation.
            for key in ('HOME', 'USERPROFILE', 'LOCALAPPDATA', 'ANDROID_USER_HOME'):
                if key in env:
                    child[key] = env[key]
        if name == 'desktop-windows':
            # Build only: windows_native isolates the app in OUT before launch.
            for key in ('USERPROFILE', 'LOCALAPPDATA', 'APPDATA', 'USERNAME', 'COMPUTERNAME'):
                if key in env:
                    child[key] = env[key]

        def fixture(key, script, *extra):
            argv = [sys.executable, '-E', '-s', '-B', str(SCRIPTS / f'{script}.py'),
                    '--host', HOST, '--port', '0', *extra]
            port = _start(cleanup, work, service, script, argv)
            child[key + '_PORT'] = port
            child[key + '_LOCAL'] = child[key + '_URL'] = f'http://{HOST}:{port}'

        if name in STATIC:
            port = cleanup.enter_context(_static(web))
        else:
            if spec.mock_llm:
                fixture('MOCK_LLM', 'mock_llm')
            if spec.mcp_ttl:
                fixture('MCP_TEST', 'mcp_test_server', '--ask-timeout', '20', '--token-ttl', str(spec.mcp_ttl))
            if spec.test_site:
                fixture('TEST_SITE', 'browser_test_site')
            endpoint = child.get('MOCK_LLM_URL', f'http://{HOST}:1') + '/v1'
            settings = dict(service, CORE_SETUP_CODE='DEV-SETUP', LLM_API_KEY='mock', LLM_MODEL='mock-model',
                            LLM_BASE_URL=endpoint, BROWSER_BACKEND='disabled', RUST_LOG='unum_server=info')
            argv = [str(binary), '--listen', f'{HOST}:0', '--data-dir', str(work / 'data')]
            if spec.web:
                argv.extend(['--web-dir', str(web)])
            settings.update(_postgres(env, ident))
            port = _start(cleanup, work, settings, 'unum-server', argv, server=True)
        child['BASE'] = child['UNUM_TEST_BASE'] = f'http://{HOST}:{port}'
        log.write(f"native {ident} on {child['BASE']}\n".encode())
        log.flush()
        yield child
