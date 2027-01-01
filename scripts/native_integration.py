"""Run named integrations against disposable host processes. No container fallback."""

import argparse
from contextlib import ExitStack
from functools import partial
import os
from pathlib import Path
import re
import secrets
import subprocess
import signal
import sys
import tempfile
import time
import threading

from integration import jobs, parallel, suite_ids
from integration_resources import STATIC, ENVD_SUITES, requirements
from integration_suites import SUITES, command, unsupported
from verify_host import setup, postgres_fixture
from verify_lock import lease

CONTAINER_ONLY = {'browser', 'ui-browser', 'e2e', 'external'}
MOCK = (ENVD_SUITES - {'e2e'}) | {'mock-envd'}
# No new suite gains host privileges by being added to the container registry.
NATIVE = STATIC | MOCK | {
    'queue', 'vault', 'mcp-refresh', 'ui-instructions', 'ui-turns', 'ui-history',
    'ui-drop', 'ui-files', 'ui-flows', 'ui-flows-phone', 'ui-mcp',
    'ui-tour-settings', 'ui-tour-settings-extra', 'desktop-linux', 'desktop-windows', 'android',
}


def describe(name):
    if name == 'mock-envd':
        return 'native server, dedicated PostgreSQL 18 (NATIVE_PG_ROOT), loopback LLM, mock envd (no shell)'
    if name in STATIC:
        return 'native static web + Playwright (no API server)'
    resources = requirements(name)
    parts = ['native server', 'dedicated PostgreSQL 18 (NATIVE_PG_ROOT)']
    for enabled, label in [(resources.web, 'web + Playwright'), (resources.mock_llm, 'loopback LLM'),
                           (resources.mcp_ttl, 'loopback MCP'), (resources.native_module, 'local module'),
                           (name in MOCK, 'mock envd (no shell)'), (name == 'android', 'unum_test emulator'),
                           (name.startswith('desktop-'), 'native bundle + test shell')]:
        if enabled:
            parts.append(label)
    return ', '.join(parts)


def selection(targets):
    if not targets:
        raise ValueError('Name at least one native suite')
    names = []
    for target in targets:
        match = re.fullmatch(r'([a-z0-9-]+)(?:\*([1-9][0-9]*))?', target)
        if not match or match[1] not in NATIVE:
            raise ValueError(f'{target}: not a native contract; choose an explicit container or external profile')
        name = match[1]
        if name in SUITES and (reason := unsupported(name)):
            raise ValueError(f'{name}: {reason}')
        names.extend([name] * int(match[2] or 1))
    return names


def environment():
    # Build tools need host SDK configuration, not inherited deployment/test addresses.
    prefixes = ('UNUM_', 'CORE_', 'LLM_', 'AWS_', 'DATABASE_', 'HUB_', 'VAULT_', 'ENVD_',
                'CAPSULE_', 'PG', 'NATIVE_PG_', 'BROWSER_', 'DOCKER_', 'COMPOSE_', 'TEST_', 'MOCK_', 'MCP_', 'BIFROST_')
    env = {k: v for k, v in os.environ.items() if not k.upper().startswith(prefixes)
           and k.upper() not in ('BASE', 'OUT', 'STACK', 'NET', 'ENV_FILE', 'PYTHONOPTIMIZE')}
    if not env.get('ANDROID_HOME') and not env.get('ANDROID_SDK_ROOT'):
        if os.name == 'nt' and env.get('LOCALAPPDATA'):
            env['ANDROID_HOME'] = str(Path(env['LOCALAPPDATA']) / 'Android/Sdk')
        elif sys.platform in ('linux', 'darwin'):
            env['ANDROID_HOME'] = str(Path.home() / ('Library/Android/sdk' if sys.platform == 'darwin' else 'Android/Sdk'))
    env.update(UNUM_TEST_TRANSPORT='native', NO_PROXY='localhost,127.0.0.1,::1',
               PYTHONUNBUFFERED='1', PYTHONUTF8='1')
    if os.name != 'nt':
        env['no_proxy'] = env['NO_PROXY']
    if os.getenv('UNUM_FLUTTER_ROOT'):
        env['UNUM_FLUTTER_ROOT'] = os.environ['UNUM_FLUTTER_ROOT']
    if os.getenv('UNUM_TEST_WSL_GUEST') == 'unum_test':
        env['UNUM_TEST_WSL_GUEST'] = 'unum_test'
    return env


def build_resources(names):
    if any(name not in STATIC for name in names):
        yield 'rust'
    if any(name.startswith('desktop-') or name.startswith('ui-') for name in names):
        yield 'flutter'


def invoke(argv, cwd, env, log, cancelled):
    from native_stack import _stop
    if cancelled.is_set():
        raise RuntimeError('Native suite cancelled')
    with subprocess.Popen(argv, cwd=cwd, env=env, stdout=log, stderr=subprocess.STDOUT,
                          start_new_session=os.name == 'posix') as proc:
        deadline = time.monotonic() + 1800
        while proc.poll() is None:
            if cancelled.is_set() or time.monotonic() >= deadline:
                _stop(proc)
                raise RuntimeError('Native suite cancelled or timed out')
            try:
                proc.wait(timeout=.25)
            except subprocess.TimeoutExpired:
                continue
        if proc.returncode:
            raise subprocess.CalledProcessError(proc.returncode, argv)


def execute(names, limit, cancelled=None):
    cancelled = cancelled or threading.Event()
    from native_build import prepare
    from native_stack import stack
    run = Path('out/runs', 'native-' + secrets.token_hex(8)).resolve()
    run.mkdir(parents=True, mode=0o700)
    print('Artifacts:', run, flush=True)
    start = time.monotonic()
    # Do not retain server data, browser profiles, or executables alongside logs.
    with tempfile.TemporaryDirectory(prefix='unum-verify-') as tmp, ExitStack() as lifetime:
        private = Path(tmp).resolve()
        with ExitStack() as build:
            for key in build_resources(names):
                # Native desktop consumers still use the worktree bundle.
                guard = lifetime if any(n.startswith('desktop-') for n in names) else build
                guard.enter_context(lease(key))
            with (run / 'prepare.log').open('wb') as log:
                env = prepare(names, private, environment(), log)
        print(f'Prepared in {time.monotonic()-start:.2f}s', flush=True)

        bundle = threading.Lock()

        def suite(name, ident, log):
            work = private / ident
            work.mkdir(mode=0o700)
            isolated = dict(env, UNUM_TEST_ROOT=str(work), UNUM_TEST_TRANSPORT='native')
            # Never give builds or test clients the server fixture directory.
            if name not in STATIC:
                isolated['NATIVE_PG_ROOT'] = os.environ.get('NATIVE_PG_ROOT', '')
            with ExitStack() as scope:
                if name == 'desktop-windows':
                    scope.enter_context(bundle)
                child = scope.enter_context(stack(name, ident, run, isolated, log))
                argv = (['uv', 'run', '-q', 'scripts/mock_envd.py', '--contract']
                        if name == 'mock-envd' else command(name, child))
                if name == 'vault':
                    argv = postgres_fixture(argv, os.environ)
                    if os.environ.get('UNUM_TEST_CLUSTER_URL'):
                        child['UNUM_TEST_CLUSTER_URL'] = os.environ['UNUM_TEST_CLUSTER_URL']
                invoke(argv, '.', child, log, cancelled)

        tasks = {ident: partial(suite, name, ident) for _, name, ident in suite_ids(names)}
        failed = parallel(run, tasks, limit)
        if failed:
            print('Failed:', *failed)
        return min(len(failed), 125)


def main():
    setup()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('targets', nargs='+')
    parser.add_argument('--plan', action='store_true')
    args = parser.parse_args()
    try:
        names = selection(args.targets)
        limit = jobs(len(names))
    except ValueError as exc:
        parser.error(str(exc))
    for name in dict.fromkeys(names):
        print(name, describe(name), flush=True)
    if args.plan:
        return 0
    if os.name != 'nt':
        os.umask(0o077)
    # SIGTERM normally terminates Python without unwinding ExitStack. Stop
    # scheduling and join active leaves before releasing their data roots.
    cancelled = threading.Event()
    def terminate(sig, frame):
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        cancelled.set()
        raise SystemExit(128 + sig)
    signal.signal(signal.SIGINT, terminate)
    signal.signal(signal.SIGTERM, terminate)
    return execute(names, limit, cancelled)


if __name__ == '__main__':
    sys.exit(main())
