"""Run the existing browser and vault scenarios against disposable Rust modules."""
import atexit
import json
import os
import re
from pathlib import Path
import subprocess
import tempfile


def browser_argv(env, *, browser=True):
    stack = env.get('STACK', '')
    match = re.fullmatch(r'unum-([0-9a-f]{12}-[0-9a-f]{16})-[0-9]+', stack)
    if not match or env.get('UNUM_IMAGE_TAG') != 'verify-' + match[1]:
        raise ValueError('Expected a private browser integration stack')
    return ['docker', 'run', '--rm', '-i', '--pull=never', '--name', stack + '-module',
            '--network', stack + '_cdp' if browser else 'none', '--read-only', '--cap-drop=ALL',
            '--security-opt=no-new-privileges', '--tmpfs', '/tmp:rw,nosuid,nodev,noexec,mode=1777',
            *(['-e', 'TEST_CDP=http://browser:9222'] if browser else []), 'unum-test-module:' + env['UNUM_IMAGE_TAG']]


def client(*, browser=False):
    import httpx
    container = os.environ.get('UNUM_TEST_TRANSPORT') == 'container'
    if not container and not os.environ.get('UNUM_TEST_CLUSTER_URL'):
        raise RuntimeError('UNUM_TEST_CLUSTER_URL required: run inside tools/pg-capsule-fixture/workspace.py')
    native = os.environ.get('UNUM_TEST_TRANSPORT') == 'native'
    if browser and native:
        if not re.fullmatch(r'http://127\.0\.0\.1:[1-9][0-9]{0,4}', os.environ.get('TEST_CDP', '')):
            raise RuntimeError('native browser fixture requires a private loopback TEST_CDP')
    tmp = None if container else tempfile.TemporaryDirectory()
    binary = Path(os.environ.get('CARGO_TARGET_DIR') or 'target') / 'debug/examples' / (
        'module_check.exe' if os.name == 'nt' else 'module_check')
    if native:
        binary = Path(os.environ['UNUM_TEST_MODULE'])
    argv = browser_argv(os.environ, browser=browser) if container else [binary.resolve(), tmp.name]
    # Keep loopback fixture traffic out of inherited system proxies.
    env = None if container else dict(os.environ, NO_PROXY='127.0.0.1', no_proxy='127.0.0.1')
    proc = subprocess.Popen(argv, encoding='utf-8', env=env,
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    @atexit.register
    def close():
        try:
            proc.stdin.close()
            proc.wait(timeout=10)
        except (BrokenPipeError, subprocess.TimeoutExpired):
            proc.kill()
            proc.wait()
        finally:
            if tmp:
                tmp.cleanup()

    def invoke(request):
        data = json.loads(request.content) if request.content else None
        print(json.dumps([request.method, request.url.path, data]), file=proc.stdin, flush=True)
        line = proc.stdout.readline()
        if not line:
            raise RuntimeError('module_check closed its response stream; check the fixture startup diagnostics')
        status, result = json.loads(line)
        return httpx.Response(status, json=result)

    return httpx.Client(base_url='http://fixture', transport=httpx.MockTransport(invoke))
