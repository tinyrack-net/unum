"""Pair a disposable envd through the same API as a standalone installation."""
import json
import os
import re
import subprocess
import time
import urllib.request

NAME = 'test-linux'


def pair(base, token):
    stack = os.environ['STACK']
    if not re.fullmatch(r'unum-[0-9a-f]{12}-[0-9a-f]{16}-[0-9]+', stack) or base != os.environ['BASE']:
        raise ValueError('Expected an isolated scripts/test.sh stack')

    def environments(body=None):
        req = urllib.request.Request(base + '/api/envs', data=body, headers={
            'Authorization': 'Bearer ' + token, 'Content-Type': 'application/json'})
        with urllib.request.urlopen(req, timeout=5) as response:
            return json.load(response)

    assert environments() == [], 'fresh accounts must have no environments'
    pairing = environments(json.dumps({'name': NAME}).encode())['pairing_token']
    # Only the test binary is mounted. No user data or Docker socket.
    subprocess.run([
        'docker', 'run', '--rm', '-d', '--name', stack + '-envd',
        '--network', stack + '_control', '--workdir', '/workspace',
        '--mount', 'type=bind,src=' + os.environ['ENVD_BIN'] + ',dst=/envd,readonly',
        '-e', 'HOME=/workspace', '-e', 'ENVD_HUB_URL=ws://core:7000',
        '-e', 'ENVD_NAME=' + NAME, '-e', 'ENVD_TOKEN',
        'debian:trixie-slim', '/envd',
    ], env={**os.environ, 'ENVD_TOKEN': pairing}, check=True, stdout=subprocess.DEVNULL)
    for _ in range(100):
        if any(e['name'] == NAME and e['state'] == 'connected' for e in environments()):
            return NAME
        time.sleep(.1)
    raise TimeoutError('test envd did not connect')
