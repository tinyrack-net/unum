"""Pair a disposable envd through the same API as a standalone installation."""
import atexit
import http.client
import json
import os
from pathlib import Path
import re
import subprocess
import time
import urllib.request

NAME = 'test-linux'


def pair(base, token):
    transport = os.environ.get('UNUM_TEST_TRANSPORT', 'container')
    if transport == 'native':
        return _native(base, token)
    if transport != 'container':
        raise ValueError('Unknown test transport')
    stack = os.environ['STACK']
    match = re.fullmatch(r'unum-([0-9a-f]{12}-[0-9a-f]{16})-[0-9]+', stack)
    if not match or base != os.environ['BASE'] or not re.fullmatch(r'http://127\.0\.0\.1:[0-9]+', base):
        raise ValueError('Expected an isolated integration stack')
    tag = 'verify-' + match[1]
    if os.environ.get('UNUM_IMAGE_TAG') != tag:
        raise ValueError('Fixture image does not belong to this run')

    def environments(body=None):
        req = urllib.request.Request(base + '/api/envs', data=body, headers={
            'Authorization': 'Bearer ' + token, 'Content-Type': 'application/json'})
        with urllib.request.urlopen(req, timeout=5) as response:
            return json.load(response)

    assert environments() == [], 'fresh accounts must have no environments'
    pairing = environments(json.dumps({'name': NAME}).encode())['pairing_token']
    # The image is local to this run. No host mounts, registry pulls or socket.
    subprocess.run([
        'docker', 'run', '--pull=never', '--rm', '-d', '--name', stack + '-envd',
        '--network', stack + '_control', '--workdir', '/workspace',
        '-e', 'HOME=/workspace', '-e', 'ENVD_HUB_URL=ws://core:7000',
        '-e', 'ENVD_NAME=' + NAME, '-e', 'ENVD_TOKEN',
        'unum-test-envd:' + tag,
    ], env={**os.environ, 'ENVD_TOKEN': pairing}, check=True, stdout=subprocess.DEVNULL)
    for _ in range(100):
        if any(e['name'] == NAME and e['state'] == 'connected' for e in environments()):
            return NAME
        time.sleep(.1)
    raise TimeoutError('test envd did not connect')


def _stop(child):
    try:
        child.stdin.close()
    except BrokenPipeError:
        pass
    try:
        child.wait(timeout=3)
    except subprocess.TimeoutExpired:
        child.kill()
        child.wait()


def _native(base, token):
    match = re.fullmatch(r'http://127\.0\.0\.1:([1-9][0-9]{0,4})', base)
    if not match or int(match[1]) > 65535 or base != os.environ.get('BASE'):
        raise ValueError('Expected isolated native loopback server')

    def environments(body=None):
        # Never follow redirects or use a proxy with an account token.
        conn = http.client.HTTPConnection('127.0.0.1', int(match[1]), timeout=5)
        try:
            conn.request('POST' if body else 'GET', '/api/envs', body, headers={
                'Authorization': 'Bearer ' + token, 'Content-Type': 'application/json'})
            response = conn.getresponse()
            if not 200 <= response.status < 300:
                raise RuntimeError(f'Environment API: {response.status}')
            return json.load(response)
        finally:
            conn.close()

    if environments() != []:
        raise ValueError('Expected a fresh account without environments')
    pairing = environments(json.dumps({'name': NAME}))['pairing_token']
    # UI scripts have different PEP 723 dependencies. Run the mock's own
    # environment; only a private pipe carries the env-hub credential.
    script = Path(__file__).resolve().parents[1] / 'mock_envd.py'
    keys = {'PATH', 'SYSTEMROOT', 'WINDIR', 'SYSTEMDRIVE', 'PATHEXT', 'HOME', 'USERPROFILE',
            'LOCALAPPDATA', 'APPDATA', 'XDG_CACHE_HOME', 'TMP', 'TEMP', 'TMPDIR', 'UV_CACHE_DIR',
            'UV_PYTHON_INSTALL_DIR', 'UV_PYTHON', 'UV_OFFLINE', 'UV_LINK_MODE'}
    env = {k: v for k, v in os.environ.items() if k.upper() in keys}
    env.update(BASE=base, UNUM_TEST_TRANSPORT='native')
    child = subprocess.Popen(['uv', 'run', '-q', str(script), '--serve'], env=env,
                             stdin=subprocess.PIPE, stdout=subprocess.DEVNULL)
    try:
        child.stdin.write((json.dumps(pairing) + '\n').encode())
        child.stdin.flush()
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            if child.poll() is not None:
                raise RuntimeError('mock envd stopped before pairing')
            if any(e['name'] == NAME and e['state'] == 'connected' and e['hostname'] == 'mock-envd'
                   for e in environments()):
                atexit.register(_stop, child)
                return NAME
            time.sleep(.05)
        raise TimeoutError('mock envd did not connect')
    except BaseException:
        _stop(child)
        raise
