"""Schedule independent Cargo and Flutter chains, never their shared consumers."""

import hashlib
import os
import shutil
import subprocess as sp
import time
import tempfile
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from pathlib import Path
from threading import Event

from integration_resources import requirements
from verify_lock import lease
from verify_host import native

STAMP = Path('out/flutter-inputs')


def flutter_inputs():
    """Proof of dependency resolution only, not a test result cache."""
    flutter = shutil.which('flutter')
    if not flutter or Path('app/pubspec_overrides.yaml').exists():
        return None
    sdk = Path(flutter).resolve().parent / 'cache'
    files = [sdk / 'flutter.version.json', sdk / 'engine.stamp', Path('app/pubspec.yaml'),
             Path('app/pubspec.lock'), Path('app/.dart_tool/package_config.json'),
             Path('app/l10n.yaml'), *sorted(Path('app/lib/src/l10n/arb').glob('*.arb')),
             *sorted(Path('app/lib/src/l10n/generated').glob('*.dart'))]
    h = hashlib.sha256()
    for file in files:
        if not file.is_file():
            return None
        h.update(str(file).encode() + b'\0' + hashlib.sha256(file.read_bytes()).digest())
    return h.hexdigest()


def server_test(cmd):
    return cmd[:2] == ['flutter', 'test'] and (
        not any(x.startswith('test/') for x in cmd[2:]) or 'test/local_server_test.dart' in cmd
    )


def resources(cmd):
    if cmd[0] == 'scripts/integration.py':
        names = {t.partition('*')[0] for t in cmd[1:]}
        rust = names & {'--full', 'desktop-linux', 'desktop-windows'} or any(
            requirements(name).native_envd or requirements(name).native_module for name in names)
        flutter = names & {'--full', 'desktop-linux', 'desktop-windows'}
        return (('rust',) if rust else ()) + (('flutter',) if flutter else ())
    if server_test(cmd):
        return ('rust', 'flutter')
    if cmd[:2] == ['cargo', 'fmt']:
        return ()
    if cmd[0] == 'cargo' or cmd[3:4] in (['scripts/test_accounts.py'], ['scripts/mock_oidc.py']):
        return ('rust',)
    if cmd[0] in ('flutter', 'scripts/ui-check', 'scripts/capture'):
        return ('flutter',)
    return ()


def execute(plan, metrics, *, quick=False, serial=False):
    stop = Event()

    def chain(steps, held=None, initial_wait=0):
        try:
            return run_steps(steps, held, initial_wait)
        except BaseException:
            stop.set()
            raise

    def run_steps(steps, held, initial_wait):
        for cwd, original in steps:
            if stop.is_set():
                break
            cmd = original.copy()
            with ExitStack() as stack:
                wait = initial_wait + sum(stack.enter_context(lease(key))
                                          for key in resources(cmd) if key != held)
                initial_wait = 0
                if stop.is_set():
                    break
                test = cmd[:2] == ['flutter', 'test']
                inputs = flutter_inputs() if test else None
                if quick and inputs and STAMP.is_file() and STAMP.read_bytes() == inputs.encode():
                    cmd.append('--no-pub')
                argv, extra = native(cmd)
                if argv[:2] == ['docker', 'compose'] and '--env-file' in argv:
                    tmp = stack.enter_context(tempfile.TemporaryDirectory())
                    empty = Path(tmp).resolve() / 'empty.env'
                    empty.touch()
                    extra['ENV_FILE'] = str(empty)
                    argv[argv.index('--env-file') + 1] = str(empty)
                if server_test(cmd):
                    server = 'unum-server.exe' if os.name == 'nt' else 'unum-server'
                    extra['UNUM_TEST_SERVER'] = str((Path(os.getenv('CARGO_TARGET_DIR') or 'target') / 'debug' / server).resolve())
                env = dict(os.environ, **extra) if extra else None
                if cmd[3:4] in (['scripts/test_accounts.py'], ['scripts/mock_oidc.py']):
                    env = {k: v for k, v in os.environ.items() if not k.upper().startswith(
                        ('CORE_', 'HUB_', 'VAULT_', 'BROWSER_', 'ENVD_', 'LLM_', 'AWS_', 'DATABASE_', 'OIDC_TEST_'))}
                    env.update(NO_PROXY='localhost,127.0.0.1,::1', PYTHONUTF8='1')
                print(cwd, *cmd, flush=True)
                start = time.monotonic()
                status = sp.run(argv, cwd=cwd, env=env, check=False).returncode
                elapsed = time.monotonic() - start
                metrics.record(cmd, elapsed, status, wait)
                print(metrics.run, cmd[0], round(elapsed, 2), 's', flush=True)
                if status:
                    stop.set()
                    return status
                if test and inputs and '--no-pub' not in cmd and inputs == flutter_inputs():
                    STAMP.write_text(inputs)
        return 0

    # Preserve script/contract checks at the front and integration suites at the end.
    # Never overlap server builds with consumers of target/debug/unum-server.
    rust = [step for step in plan if step[1][0] == 'cargo']
    build = next((i for i, (_, cmd) in enumerate(plan) if cmd[:2] == ['cargo', 'build']), None)
    if build is not None:
        end = max(i for i, (_, cmd) in enumerate(plan)
                  if cmd[0] == 'cargo' or server_test(cmd) or cmd[3:4] in (['scripts/test_accounts.py'], ['scripts/mock_oidc.py'])) + 1
        status = chain(plan[:build])
        if status:
            return status
        with lease('rust') as wait:
            status = chain(plan[build:end], 'rust', wait)
        return status or chain(plan[end:])
    if serial or not rust:
        return chain(plan)
    other = [step for step in plan if step[1][0] != 'cargo']
    first = next((i for i, step in enumerate(other) if resources(step[1]) == ('flutter',)), None)
    if first is None:
        return chain(plan)
    last = next((i for i, step in enumerate(other) if step[1][0] in ('scripts/integration.py', 'scripts/native_integration.py')), len(other))
    if last <= first:
        return chain(plan)
    status = chain(other[:first])
    if status:
        return status
    with ThreadPoolExecutor(max_workers=1) as pool:
        worker = pool.submit(chain, rust)
        status = chain(other[first:last])
        status = worker.result() or status
    return status or chain(other[last:])
