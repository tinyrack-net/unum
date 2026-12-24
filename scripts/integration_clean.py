"""Remove only inactive integration Docker resources recorded in this checkout."""

import argparse
import os
import re
import stat
import subprocess
import sys
import time
import tempfile
from contextlib import ExitStack
from pathlib import Path

import integration
import verify_lock


RUN = re.compile(r'[0-9a-f]{16}')


def _check(path, *, directory=False):
    info = path.lstat()
    if (getattr(info, 'st_file_attributes', 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT
            or (os.name != 'nt' and info.st_uid != os.geteuid())
            or (directory and not stat.S_ISDIR(info.st_mode))
            or (not directory and (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1))):
        raise PermissionError(f'Unsafe integration path: {path}')
    return info


def _record(path):
    info = _check(path)
    with path.open('rb') as stream:
        if not os.path.samestat(info, os.fstat(stream.fileno())):
            raise PermissionError(f'Replaced integration record: {path}')
        data = stream.read(257)
        if len(data) > 256:
            raise ValueError(f'Oversized integration record: {path}')
        return data.decode('ascii').removesuffix('\n').removesuffix('\r')


def _stacks(directory, prefix):
    # Validate the entire run before removing even the first container.
    for path in sorted(directory.iterdir()):
        if not path.name.endswith('.stack'):
            continue
        if not re.fullmatch(r'[a-z0-9][a-z0-9_-]*\.stack', path.name):
            raise ValueError(f'Invalid stack file: {path}')
        match = re.fullmatch(rf'({re.escape(prefix)}-[0-9]+) (10\.241\.([1-9][0-9]{{0,2}}))',
                             _record(path))
        if not match or int(match[3]) > 254:
            raise ValueError(f'Invalid stack record: {path}')
        yield match[1], match[2]


def _remove(wt, run, stacks):
    with tempfile.TemporaryDirectory() as tmp:
        empty = Path(tmp).resolve() / 'empty.env'
        empty.touch()
        _remove_scoped(wt, run, stacks, str(empty))


def _remove_scoped(wt, run, stacks, empty):
    env = dict(integration.environment(wt, run), ENV_FILE=empty)
    integration.pin_engine(env)
    quiet = dict(stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for stack, net in stacks:
        child = dict(env, STACK=stack, NET=net)
        for suffix in ('-envd', '-module'):
            subprocess.run(['docker', 'rm', '-f', stack + suffix], env=child, **quiet)
        subprocess.run(['docker', 'compose', '-p', stack, '--env-file', empty,
                        '-f', 'deploy/compose.yaml', '-f', 'deploy/compose.test.yaml',
                        'down', '--remove-orphans', '-v', '-t', '2'], env=child, check=True)
    for image in ('server', 'browser', 'test-envd', 'test-module'):
        ref = f'unum-{image}:verify-{wt}-{run}'
        if subprocess.run(['docker', 'image', 'inspect', ref], env=env, **quiet).returncode == 0:
            subprocess.run(['docker', 'image', 'rm', ref], env=env, check=True)


def _clean_run(directory, wt, cutoff):
    run = directory.name
    if not RUN.fullmatch(run):
        return
    owner = directory / 'owner'
    active = directory / 'active'
    try:
        info = _check(directory, directory=True)
        if info.st_mtime > cutoff or _record(owner) != wt:
            return
        lock = _check(active)
    except FileNotFoundError:
        return  # Not an integration run.
    with ExitStack() as locks:
        try:
            locks.enter_context(verify_lock.file_lock(active, timeout=0))
        except TimeoutError:
            print(f'Active: {run}')
            return
        current = _check(directory, directory=True)
        if (not os.path.samestat(info, current) or current.st_mtime > cutoff
                or not os.path.samestat(lock, _check(active)) or _record(owner) != wt):
            return
        if os.path.lexists(directory / 'incomplete'):
            raise ValueError(f'Interrupted run {run}: inspect remaining processes before manual cleanup')
        stacks = list(_stacks(directory, f'unum-{wt}-{run}'))
        _remove(wt, run, stacks)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--run', metavar='ID')
    mode.add_argument('--stale', action='store_true')
    args = parser.parse_args(argv)
    if args.run is not None and not RUN.fullmatch(args.run):
        parser.error('expected 16 lowercase hexadecimal digits')
    if os.environ.get('KEEP'):
        print('KEEP set; retaining integration resources')
        return 0
    out = Path.cwd() / 'out'
    runs = out / 'runs'
    try:
        try:
            _check(out, directory=True)
            _check(runs, directory=True)
        except FileNotFoundError:
            return 0
        wt = integration.worktree_id()
        if not re.fullmatch(r'[0-9a-f]{12}', wt):
            raise ValueError('Invalid worktree ID')
        cutoff = time.time() - 86400 if args.stale else float('inf')
        candidates = sorted(runs.iterdir()) if args.stale else [runs / args.run]
        for directory in candidates:
            _clean_run(directory, wt, cutoff)
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        print(f'clean: {exc}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    os.chdir(Path(__file__).resolve().parents[1])
    sys.exit(main())
