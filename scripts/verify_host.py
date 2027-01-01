"""Translate logical verification commands into native processes, without a shell."""

import os
import shutil
import sys
from pathlib import Path


def setup():
    os.chdir(Path(__file__).resolve().parents[1])
    if sys.platform == 'linux':
        # A non-interactive WSL session can inherit the Windows SDK first.
        for tool in ('cargo', 'flutter'):
            current = shutil.which(tool) or ''
            override = os.getenv('UNUM_FLUTTER_ROOT') if tool == 'flutter' else None
            if current and not current.startswith('/mnt/') and not override:
                continue
            roots = [Path.home() / '.cargo'] if tool == 'cargo' else [
                Path.home() / '.local/share/mise/installs/flutter/latest',
                Path.home() / 'flutter', Path.home() / 'develop/flutter',
            ]
            if override:
                roots.insert(0, Path(override))
            for root in roots:
                folder = root / 'bin'
                if os.access(folder / tool, os.X_OK):
                    os.environ['PATH'] = str(folder.resolve()) + os.pathsep + os.environ['PATH']
                    break


def native(cmd, *, windows=os.name == 'nt'):
    argv = list(cmd)
    extra = {}
    if argv[0] == 'env':
        argv.pop(0)
        while argv and '=' in argv[0]:
            key, value = argv.pop(0).split('=', 1)
            extra[key] = value
    if argv[0] == 'python3':
        argv[0] = sys.executable
    elif argv[0] == 'scripts/ui-check':
        argv[:1] = [sys.executable, 'scripts/ui_check.py']
    elif argv[0] == 'scripts/capture':
        extra['UNUM_CAPTURE_PATH'] = os.environ['PATH']
        argv[:1] = ['uv', 'run', '-q', 'scripts/ui/capture.py']
    elif argv[0] in ('scripts/integration.py', 'scripts/native_integration.py'):
        argv.insert(0, sys.executable)
    elif argv[0] in ('flutter', 'dart'):
        if windows:
            # Windows executes SDK command shims through cmd.exe. Reject shell
            # expansion in user-provided filters instead of reinterpreting it.
            if any(c in arg for arg in argv[1:] for c in '\r\n&|<>^%!"()'):
                raise SystemExit('Unsafe Windows SDK argument; use a simpler filter')
            name = argv[0] + '.bat'
            argv[0] = shutil.which(name) or shutil.which(argv[0]) or name
        elif sys.platform == 'linux' and (shutil.which(argv[0]) or '').startswith('/mnt/'):
            raise SystemExit('Use a Linux Flutter SDK in WSL')
    return argv, extra


def postgres_fixture(argv, env):
    """Wrap Linux database tests only; never consult a deployment URL."""
    if env.get('UNUM_TEST_CLUSTER_URL'):
        return argv
    root = env.get('UNUM_TEST_PG_ROOT')
    if not root or not sys.platform.startswith('linux'):
        raise RuntimeError('Database tests require Linux with UNUM_TEST_PG_ROOT pointing to a PostgreSQL 18 usr tree')
    return [sys.executable, '-B', 'tools/pg-capsule-fixture/workspace.py', '--root', root, '--', *argv]
