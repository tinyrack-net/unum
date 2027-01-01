"""Explicit Docker integration runner. No Docker access at import or planning time."""

import argparse
from collections import Counter
from contextlib import nullcontext
from concurrent.futures import ThreadPoolExecutor, as_completed
import hashlib
from functools import partial
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys
import threading
import time

from integration_build import prerequisites
from integration_stack import stack
from integration_resources import describe, image_services
from integration_suites import ORDER, SUITES, command, unsupported
from verify_host import setup, postgres_fixture
from verify_lock import file_lock


def worktree_id():
    # Match the original `pwd -P | sha256sum` owner, including the newline.
    return hashlib.sha256(os.fsencode(Path.cwd().resolve()) + b'\n').hexdigest()[:12]


def local_engine():
    """Resolve the current engine once, rejecting remote transports before a build."""
    context = os.environ.get('DOCKER_CONTEXT')
    endpoint = os.environ.get('DOCKER_HOST') if not context else None
    if not endpoint:
        cmd = ['docker', 'context', 'inspect', *([context] if context else []),
               '--format', '{{.Endpoints.docker.Host}}']
        endpoint = subprocess.check_output(cmd, timeout=10, text=True).strip()
    if not re.fullmatch(r'(?:unix:///[^\r\n]+|npipe:////\./pipe/[a-zA-Z0-9_.-]+)', endpoint):
        raise ValueError('Only a local Unix socket or Windows named pipe is supported')
    return endpoint


def pin_engine(env):
    endpoint = local_engine()
    env.pop('DOCKER_CONTEXT', None)
    env['DOCKER_HOST'] = endpoint


def environment(wt, run):
    excluded = ('COMPOSE_', 'LLM_', 'AWS_', 'MCP_TEST_', 'TEST_SITE_', 'MOCK_LLM_')
    # Compose supplies its own core/core peer URL. Do not inherit deployment DSNs.
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(excluded) and not k.endswith('_DATABASE_URL')}
    for key in ('BROWSER_SECCOMP_PROFILE', 'POSTGRES_PASSWORD', 'NET', 'BASE', 'OUT',
                'ENVD_TOKEN', 'TEST_CDP', 'UNUM_TEST_SERVER', 'UNUM_SERVER'):
        env.pop(key, None)
    # Never route loopback requests (including test authentication) via host proxies.
    env.update(NO_PROXY='127.0.0.1,localhost,::1', no_proxy='127.0.0.1,localhost,::1')
    env.update(UNUM_TEST_TRANSPORT='container', STACK=f'unum-{wt}-{run}', UNUM_IMAGE_TAG=f'verify-{wt}-{run}',
               ENV_FILE=os.devnull, DATABASE_URL='',
               UNUM_BIND='127.0.0.1', UNUM_PORT='0', PYTHONUNBUFFERED='1',
               ENVD_BIN=str((Path(env.get('CARGO_TARGET_DIR') or 'target') / 'debug' /
                             ('envd.exe' if os.name == 'nt' else 'envd')).resolve()))
    return env


def selection(targets, full):
    if bool(targets) == full:
        raise ValueError('Specify suites or --full, not both')
    names, skipped = [], []
    for target in ORDER if full else targets:
        match = re.fullmatch(r'([a-z0-9-]+)(?:\*([1-9][0-9]*))?', target)
        if not match or match[1] not in SUITES:
            raise ValueError('Invalid integration target: ' + target)
        name = match[1]
        reason = unsupported(name)
        if reason:
            # Explicit host requests must never be silently downgraded.
            if full and name in ('desktop-linux', 'desktop-windows'):
                skipped.append(f'{name}: {reason}')
                continue
            raise ValueError(f'{name}: {reason}')
        names.extend([name] * int(match[2] or 1))
    if not names:
        raise ValueError('No supported suites')
    return names, skipped


def jobs(count):
    value = os.getenv('JOBS') or str(count)
    if not re.fullmatch('[1-9][0-9]*', value):
        raise ValueError('JOBS must be a positive integer')
    return min(int(value), count)


def suite_ids(names):
    counts = Counter(names)
    for n, name in enumerate(names, 1):
        yield n, name, name if counts[name] == 1 else f'{name}-{n}'


def parallel(root, tasks, limit):
    failed = []
    start = time.monotonic
    cancelled = threading.Event()

    def run(ident, fn):
        if cancelled.is_set():
            return 1, 0
        t = start()
        with (root / f'{ident}.log').open('wb') as log:
            try:
                fn(log)
                status = 0
            except Exception as exc:
                # Avoid copying arguments or process environments into reports.
                status = getattr(exc, 'returncode', 1) or 1
                message = str(exc) if isinstance(exc, (OSError, RuntimeError, ValueError)) else type(exc).__name__
                log.write(f'\nFAIL {message}\n'.encode('utf-8', errors='replace'))
                if getattr(exc, '__notes__', None):
                    log.write(b'Additional cleanup failure; inspect stack log.\n')
        return status, round(start() - t, 3)

    with ThreadPoolExecutor(max_workers=limit) as pool:
        futures = {pool.submit(run, ident, fn): ident for ident, fn in tasks.items()}
        try:
            for future in as_completed(futures):
                ident = futures[future]
                status, seconds = future.result()
                with (root / 'timings').open('a', encoding='utf-8') as timings:
                    print(ident, seconds, status, file=timings)
                if status:
                    failed.append(ident)
                    print(f'FAIL {ident} ({root / ident}.log)', flush=True)
                else:
                    print(f'ok   {ident} ({seconds}s)', flush=True)
        except BaseException:
            cancelled.set()
            for future in futures:
                future.cancel()
            raise
    return failed


def invoke(argv, cwd, env, log):
    subprocess.run(argv, cwd=cwd, env=env, check=True, stdout=log, stderr=subprocess.STDOUT)


def execute(names, full, limit):
    wt, run = worktree_id(), secrets.token_hex(8)
    root = Path('out/runs', run).resolve()
    root.mkdir(parents=True, mode=0o700)
    env = environment(wt, run)
    pin_engine(env)
    print('Artifacts:', root, flush=True)
    with file_lock(root / 'active', timeout=0):
        # A killed parent can leave a live leaf after the OS releases active.
        # Do not authorize automatic cleanup until every worker has joined.
        pending = root / 'incomplete'
        pending.touch(exist_ok=False)
        (root / 'owner').write_text(wt + '\n', encoding='ascii')
        # Compose can resolve NUL as a relative path on Windows. Give both
        # the CLI and the service env_file a real, empty per-run file.
        empty = root / 'empty.env'
        empty.touch(exist_ok=False)
        env.update(ENV_FILE=str(empty), UNUM_COMPOSE_EMPTY=str(empty))
        builds = prerequisites(names, full, env)

        def prepare(steps, log):
            for cwd, argv, extra in steps:
                if argv[:2] == ['cargo', 'test']:
                    argv = postgres_fixture(argv, env)
                invoke(argv, cwd, {**env, **extra}, log)

        # Repeated Windows tests share one output bundle. Android uses its own snapshot.
        native_build = threading.Lock()

        def suite(n, name, ident, log):
            isolated = dict(env, STACK=f'{env["STACK"]}-{n}')
            guard = native_build if name == 'desktop-windows' else nullcontext()
            with guard, stack(name, ident, root, isolated, log) as child:
                argv = command(name, child)
                invoke(argv, '.', child, log)

        failed = []
        try:
            tasks = {key: partial(prepare, steps) for key, steps in builds.items()}
            failed = parallel(root, tasks, len(tasks))
            if not failed:
                tasks = {ident: partial(suite, n, name, ident)
                         for n, name, ident in suite_ids(names)}
                failed = parallel(root, tasks, limit)
        finally:
            if not env.get('KEEP'):
                for image in image_services(names).values():
                    ref = f'unum-{image}:{env["UNUM_IMAGE_TAG"]}'
                    with (root / 'cleanup.log').open('ab') as log:
                        result = subprocess.run(['docker', 'image', 'rm', ref], env=env,
                                                stdout=log, stderr=subprocess.STDOUT, timeout=45)
                        if result.returncode and 'images' not in failed:
                            failed.append(image + '-cleanup')
        if failed:
            (root / '.failed').write_text(''.join(s + '\n' for s in failed), encoding='utf-8')
            print('Failed:', *failed, flush=True)
        pending.unlink()
        return min(len(failed), 125)


def main():
    setup()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('targets', nargs='*')
    parser.add_argument('--full', action='store_true')
    parser.add_argument('--plan', action='store_true')
    args = parser.parse_args()
    try:
        names, skipped = selection(args.targets, args.full)
        limit = jobs(len(names))
    except ValueError as exc:
        parser.error(str(exc))
    for reason in skipped:
        print('Unavailable (not run):', reason)
    print('Suites:', *names, 'parallelism:', limit, flush=True)
    if args.plan:
        for name in dict.fromkeys(names):
            print(f'{name}: {describe(name)}')
        return 0
    if not shutil.which('docker'):
        parser.error('Docker CLI not found; use --plan or choose local targets')
    if os.name != 'nt':
        os.umask(0o077)
    try:
        return execute(names, args.full, limit)
    except (ValueError, OSError, subprocess.SubprocessError) as exc:
        parser.error(f'Integration preflight or execution failed: {exc}')


if __name__ == '__main__':
    sys.exit(main())
