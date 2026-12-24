"""Native suite prerequisites. The caller handles --plan and holds build locks."""

import shutil
import subprocess
import sys
from pathlib import Path
from typing import BinaryIO

from integration_native import linux_build
from integration_resources import requirements, STATIC
from verify_host import native

REPO = Path(__file__).resolve().parents[1]


def prepare(names: list[str], root: Path, env: dict, log: BinaryIO) -> dict:
    """Build once per selection and detach run inputs from mutable build outputs."""
    suites = {name.partition('*')[0] for name in names}
    specs = [requirements(name) for name in suites - {'mock-envd'}]
    web = any(spec.web for spec in specs)
    desktop = 'desktop-linux' in suites
    target = (REPO / (env.get('CARGO_TARGET_DIR') or 'target')).resolve()
    if suites - STATIC and (target == REPO or not target.is_relative_to(REPO)):
        raise ValueError('Use a private CARGO_TARGET_DIR inside this worktree')
    suffix = '.exe' if sys.platform == 'win32' else ''
    result = env.copy()
    for key in ('UNUM_TEST_SERVER', 'UNUM_TEST_WEB', 'UNUM_TEST_MODULE'):
        result.pop(key, None)

    def run(*args, cwd='.', **overrides):
        argv, extra = native(args)
        if args[0] == 'cargo':
            extra['CARGO_TARGET_DIR'] = str(target)
        log.write(('+ ' + ' '.join(argv) + '\n').encode())
        log.flush()
        subprocess.run(argv, cwd=REPO / cwd, env={**env, **extra, **overrides},
                       check=True, stdout=log, stderr=subprocess.STDOUT)

    def snapshot(binary):
        source = target / (binary + suffix)
        dest = root / 'bin' / (binary + suffix)
        dest.parent.mkdir(parents=True, exist_ok=True)
        if source.is_symlink() or not source.resolve().is_relative_to(target):
            raise ValueError('Unsafe native binary path')
        shutil.copy2(source, dest)
        return str(dest)

    if suites - STATIC:
        run('cargo', 'build', '--locked', '-p', 'unum-core')
        result['UNUM_TEST_SERVER'] = snapshot('debug/unum-server')
    if any(spec.native_module for spec in specs):
        run('cargo', 'build', '--locked', '-p', 'unum-core', '--example', 'module_check')
        result['UNUM_TEST_MODULE'] = snapshot('debug/examples/module_check')
    if desktop:
        run('cargo', 'build', '--locked', '--release', '-p', 'envd')
        snapshot('release/envd')
    if web or desktop:
        run('flutter', 'pub', 'get', '--enforce-lockfile', cwd='app')
        run('flutter', 'gen-l10n', cwd='app')
    if desktop:
        linux_build(run, root / 'bin', result['UNUM_TEST_SERVER'])
    if web:
        # Stable absolute -o for incremental compilation, separate from release
        # and capture outputs. Never serve this scratch directory directly.
        output = REPO / 'app/build/native-profile'
        if output.is_symlink() or not output.resolve().is_relative_to(REPO):
            raise ValueError('Unsafe native web output')
        run('flutter', 'build', 'web', '--profile', '--no-pub', '--no-web-resources-cdn',
            '--no-wasm-dry-run', '-t', 'lib/main.dart', '-o', str(output), cwd='app')
        for name in ('index.html', 'flutter_bootstrap.js', 'main.dart.js'):
            if not (output / name).is_file():
                raise RuntimeError(f'Incomplete Flutter web build: missing {name}')
        if any(path.is_symlink() for path in output.rglob('*')):
            raise ValueError('Native web build must not contain symlinks')
        result['UNUM_TEST_WEB'] = str(shutil.copytree(output, root / 'web'))
    return result
