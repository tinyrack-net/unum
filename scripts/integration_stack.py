"""Disposable integration suite stacks. Run from the repository root."""

import http.client
import ipaddress
import os
import random
import re
import subprocess
import sys
import tempfile
import time
from contextlib import ExitStack, contextmanager, suppress
from pathlib import Path
from typing import BinaryIO

from integration_resources import requirements
from verify_lock import file_lock


def _lock_path(number):
    if sys.platform == 'linux':
        # Share both the inode and the flock protocol with scripts/stack.sh.
        return Path(f'/tmp/unum-{os.getuid()}-net-{number}.lock')
    return Path(tempfile.gettempdir()).resolve() / f'unum-net-{number}.lock'


def _output(args, env, log):
    return subprocess.run(args, env=env, stdout=subprocess.PIPE, stderr=log,
                          check=True).stdout.decode().strip()


def _occupied(net, env, log):
    candidate = ipaddress.ip_network(f'{net}.0/24')
    listing = ['docker', 'network', 'ls', '--format', '{{.ID}}']
    ids = _output(listing, env, log).split()
    if not ids:
        return False
    # Another suite may finish between ls and inspect. Only retry if a
    # listed network actually disappeared; never assume an error means free.
    inspect = ['docker', 'network', 'inspect', '--format',
               '{{range .IPAM.Config}}{{with .Subnet}}{{println .}}{{end}}{{end}}']
    try:
        ranges = _output(inspect + ids, env, log)
    except subprocess.CalledProcessError:
        current = _output(listing, env, log).split()
        if not set(ids).difference(current):
            raise
        ranges = _output(inspect + current, env, log) if current else ''
    return any(candidate.overlaps(ipaddress.ip_network(cidr, strict=False))
               for cidr in ranges.split() if ':' not in cidr)


@contextmanager
def reserve_network(env, log):
    start = random.randrange(254)
    for offset in range(254):
        number = 1 + (start + offset) % 254
        with ExitStack() as locks:
            try:
                locks.enter_context(file_lock(_lock_path(number), timeout=0))
            except TimeoutError:
                continue
            net = f'10.241.{number}'
            if not _occupied(net, env, log):
                yield net
                return
    raise RuntimeError('No free test network')


def _stop(process):
    if process.poll() is None:
        with suppress(ProcessLookupError):
            process.terminate()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


def _fixture(cleanup, root, ident, env, script, *args):
    port = root / f'{ident}.{script}.port'
    errors = root / f'{ident}.{script}.log'
    with port.open('wb') as out, errors.open('wb') as err:
        process = subprocess.Popen([sys.executable, f'scripts/{script}.py', '--port', '0', *args],
                                   env=env, stdout=out, stderr=err)
        cleanup.callback(_stop, process)
    deadline = time.monotonic() + 3
    while process.poll() is None and time.monotonic() < deadline:
        with port.open('rb') as stream:
            line = stream.readline()
        if line.endswith(b'\n'):
            value = line.strip()
            if value.isdigit() and 0 < int(value) <= 65535:
                return value.decode('ascii')
            break
        time.sleep(0.03)
    raise RuntimeError(f'fixture failed: {script} (see {errors})')


def _ready(address):
    for attempt in range(9):
        conn = http.client.HTTPConnection(address, timeout=2)
        try:
            conn.request('GET', '/api/status')
            response = conn.getresponse()
            if response.status >= 400:
                raise RuntimeError(f'/api/status returned {response.status}')
            response.read()
            return
        except (OSError, http.client.HTTPException, RuntimeError):
            if attempt == 8:
                raise
        finally:
            conn.close()
        time.sleep(1)


def _finish(compose, env, log, spec):
    if spec.module:
        # Short-lived stdio helper, never part of the retained app stack.
        with suppress(OSError, subprocess.TimeoutExpired):
            subprocess.run(['docker', 'rm', '-f', env['STACK'] + '-module'], env=env,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
    if env.get('KEEP'):
        return
    if spec.envd:
        with suppress(OSError, subprocess.TimeoutExpired):
            subprocess.run(['docker', 'rm', '-f', env['STACK'] + '-envd'], env=env,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
    subprocess.run(compose + ['down', '-v', '-t', '2'], env=env, stdout=log,
                   stderr=subprocess.STDOUT, timeout=45, check=True)


@contextmanager
def stack(suite: str, ident: str, root: Path, env: dict, log: BinaryIO):
    """Keep the network leased through teardown, including on setup failure."""
    spec = requirements(suite)
    child = dict(env, UNUM_BIND='127.0.0.1', UNUM_PORT='0')
    name = child['STACK']
    with reserve_network(child, log) as net, ExitStack() as cleanup:
        child['NET'] = net
        (root / f'{ident}.stack').write_text(f'{name} {net}\n', encoding='utf-8')
        if spec.external:
            child['UNUM_EXTERNAL_RECORD'] = str(root / f'{ident}.stack')
            yield child
            return

        config = root / f'{ident}.env'
        child['ENV_FILE'] = str(config)
        compose = ['docker', 'compose', '-p', name, '--env-file', env.get('UNUM_COMPOSE_EMPTY', os.devnull),
                   '-f', 'deploy/compose.yaml', '-f', 'deploy/compose.test.yaml']
        if not spec.browser:
            compose.extend(['-f', 'deploy/compose.no-cdp-test.yaml',
                            '-f', 'deploy/compose.browser-disabled.yaml'])

        failure = None
        try:
            def fixture(script, *args):
                return _fixture(cleanup, root, ident, child, script, '--host', '0.0.0.0', *args)

            # Setup-only scenarios still submit a mock provider. Never let
            # an unused endpoint default to a real service or another suite.
            endpoint = 'http://127.0.0.1:1/v1'
            if spec.mock_llm:
                child['MOCK_LLM_PORT'] = fixture('mock_llm')
                endpoint = f"http://host.docker.internal:{child['MOCK_LLM_PORT']}/v1"
            config.write_text('CORE_SETUP_CODE=DEV-SETUP\nLLM_API_KEY=mock\nLLM_MODEL=mock-model\n'
                              f'LLM_BASE_URL={endpoint}\n', encoding='utf-8')

            def expose(key, script, *args):
                port = fixture(script, *args)
                child[key + '_PORT'] = port
                child[key + '_URL'] = f'http://host.docker.internal:{port}'
                child[key + '_LOCAL'] = f'http://127.0.0.1:{port}'

            if spec.mcp_ttl:
                expose('MCP_TEST', 'mcp_test_server', '--ask-timeout', '20', '--token-ttl', str(spec.mcp_ttl))
            if spec.test_site:
                expose('TEST_SITE', 'browser_test_site')
            out = root / f'{ident}.out'
            out.mkdir(exist_ok=True)
            child['OUT'] = str(out)
            subprocess.run(compose + ['up', '--no-build', '-d', '--wait', '--wait-timeout', '60', 'core'],
                           env=child, stdout=log, stderr=subprocess.STDOUT, check=True)
            address = _output(compose + ['port', 'core', '7000'], child, log)
            match = re.fullmatch(r'127\.0\.0\.1:([0-9]{1,5})', address)
            if not match or not 0 < int(match[1]) <= 65535:
                raise RuntimeError('Expected an isolated loopback port for core')
            child['BASE'] = f'http://{address}'
            log.write(f"stack {name} on {child['BASE']}\n".encode())
            log.flush()
            _ready(address)
            yield child.copy()
        except BaseException as exc:
            failure = exc
            raise
        finally:
            try:
                _finish(compose, child, log, spec)
            except (OSError, subprocess.SubprocessError) as exc:
                if failure is None:
                    raise
                failure.add_note(f'cleanup failed: {name}: {exc}')
