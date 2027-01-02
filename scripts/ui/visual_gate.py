"""Compare the PR merge result with its first parent, never with a saved golden."""

import argparse
import importlib.util
import json
import os
import re
import subprocess as sp
import sys
import tarfile
import tempfile
import threading
from contextlib import chdir
from functools import partial
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from loopback_http import ThreadingHTTPServer

ROOT = Path(__file__).resolve().parents[2]
DRIVER = ROOT / 'scripts/ui/capture.py'
# No loading indicators, focused inputs or streaming content. Wall time alone
# cannot freeze animations. Use the same driver even for an older base tree.
SCENES = (
    'settings.capsules.empty', 'settings.scheduled-tasks.detail',
    'settings.mcp', 'settings.vault', 'settings.skills', 'settings.account',
    'settings.notes', 'settings.files', 'settings.scheduled-tasks',
    'settings.this-device', 'env.default', 'settings.agents',
    'settings.notes.browse', 'settings.files.browse', 'settings.scheduled-tasks.browse',
)
CLOCK = "1782900000000"


def export(revision, tree, flutter):
    with tempfile.TemporaryFile() as archive:
        sp.run(['git', 'archive', '--format=tar', revision, 'app', 'deploy/Dockerfile'],
               cwd=ROOT, stdout=archive, check=True)
        archive.seek(0)
        with tarfile.open(fileobj=archive) as tar:
            tar.extractall(tree, filter='data')
    pins = re.findall(r'^ARG FLUTTER_VERSION=(\S+)$',
                      (tree / 'deploy/Dockerfile').read_text(), re.M)
    if pins != [flutter]:
        raise SystemExit(f'Incompatible {revision} Flutter pin {pins}; runner uses {flutter}')
    if not (tree / 'app/test/capture_scene.dart').is_file():
        raise SystemExit(f'Incompatible {revision}: missing capture entry point')


def load_driver():
    # Import by absolute path under python -I, not from either app export.
    spec = importlib.util.spec_from_file_location('capture', DRIVER)
    driver = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(driver)
    return driver


def capture(driver, tree, destination, before=None, *, surface_python=None):
    # Both exports are private to this invocation. Never accept a prebuilt
    # directory, cache stamp or browser URL from the checkout or another job.
    app = tree / 'app'
    web = app / 'build/capture'
    lock = (app / 'pubspec.lock').read_bytes()
    if (app / 'build').exists() or (app / 'pubspec_overrides.yaml').exists():
        raise SystemExit('Expected fresh app export without dependency overrides')
    sp.run([driver.flutter(), 'pub', 'get', '--enforce-lockfile'], cwd=app, check=True)
    if (app / 'pubspec.lock').read_bytes() != lock:
        raise SystemExit(f'{destination.name} dependency resolution changed pubspec.lock')
    sp.run([driver.flutter(), 'build', 'web', '--profile', '--no-pub', '--no-web-resources-cdn',
            '--no-wasm-dry-run', '-t', 'test/capture_scene.dart', '-o', 'build/capture'],
           cwd=app, check=True)
    if (app / 'pubspec.lock').read_bytes() != lock:
        raise SystemExit(f'{destination.name} build changed pubspec.lock')
    with chdir(tree):
        digest = driver.web_digest(web, source=app / 'web')
        if not digest:
            raise SystemExit('Incomplete profile build')
        if surface_python:
            sp.run([surface_python, '-I', str(ROOT / 'scripts/ui/surface_gate.py'),
                    str(web), str(ROOT / 'out/surfaces')], cwd=ROOT, check=True)
            sp.run([surface_python, '-I', str(ROOT / 'scripts/ui/header_gate.py'),
                    str(web), str(ROOT / 'out/surfaces/headers')], cwd=ROOT, check=True)
            if driver.web_digest(web, source=app / 'web') != digest:
                raise SystemExit('Profile build changed during surface checks')
        argv = [*SCENES, '--clock-ms', CLOCK, '--device', 'desktop,tablet,mobile', '--theme', 'light,dark']
        if before is not None:
            argv.extend(['--before', str(before), '--check-pixels'])
        args = driver.parse_args(argv)
        handler = partial(driver.Handler, directory=web)
        with ThreadingHTTPServer(('127.0.0.1', 0), handler) as server:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                driver.capture(args, browser_url=f'http://127.0.0.1:{server.server_port}')
            finally:
                server.shutdown()
                # Preserve failed comparisons too; never retry against head.
                captures = tree / 'out/captures'
                if captures.exists():
                    (run,) = captures.iterdir()
                    run.rename(destination)
    if not (destination / 'manifest.json').is_file():
        raise SystemExit(f'Missing {destination.name} capture manifest')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('base')
    parser.add_argument('head')
    parser.add_argument('flutter')
    parser.add_argument('--surface-python', help='Run the required merge surface gate with this venv')
    args = parser.parse_args()
    revision = sp.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
    if revision != os.environ.get('GITHUB_SHA', revision):
        raise SystemExit('Expected the event merge SHA')
    parents = sp.check_output(['git', 'show', '-s', '--format=%P', revision],
                              cwd=ROOT, text=True).split()
    if parents != [args.base, args.head]:
        raise SystemExit('Expected the PR merge commit with both event parents (fetch-depth: 2)')
    driver = load_driver()
    sdk = json.loads(sp.check_output([driver.flutter(), '--version', '--machine'], cwd=ROOT))
    if sdk['frameworkVersion'] != args.flutter:
        raise SystemExit('Installed Flutter does not match the CI pin')
    os.environ['TZ'] = 'UTC'
    output = ROOT / 'out/visual-gate'
    output.mkdir(parents=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        base, merged = Path(tmp) / 'base', Path(tmp) / 'merge'
        export(args.base, base, args.flutter)
        export(revision, merged, args.flutter)
        print(f'Capturing base {args.base}', flush=True)
        capture(driver, base, output / 'base')
        print(f'Comparing merge of {args.head} against base', flush=True)
        capture(driver, merged, output / 'merge', output / 'base', surface_python=args.surface_python)


if __name__ == '__main__':
    main()
