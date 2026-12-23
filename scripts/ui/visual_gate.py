"""Compare the PR merge result with its first parent, never with a saved golden."""

import argparse
import os
import re
import subprocess as sp
import sys
import tarfile
import tempfile
from pathlib import Path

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


def capture(tree, destination, before=None):
    app = tree / 'app'
    lock = (app / 'pubspec.lock').read_bytes()
    sp.run(['flutter', 'pub', 'get', '--enforce-lockfile'], cwd=app, check=True)
    cmd = [sys.executable, '-I', str(DRIVER), *SCENES, '--clock-ms', CLOCK,
           '--device', 'desktop,mobile', '--theme', 'light,dark']
    if before is not None:
        cmd.extend(['--before', str(before), '--check-pixels'])
    result = sp.run(cmd, cwd=tree)
    # Preserve even failed comparisons for review; never retry against head.
    captures = tree / 'out/captures'
    if captures.exists():
        (run,) = captures.iterdir()
        run.rename(destination)
    result.check_returncode()
    if not (destination / 'manifest.json').is_file():
        raise SystemExit(f'Missing {destination.name} capture manifest')
    if (app / 'pubspec.lock').read_bytes() != lock:
        raise SystemExit(f'{destination.name} build changed pubspec.lock')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('base')
    parser.add_argument('head')
    parser.add_argument('flutter')
    args = parser.parse_args()
    parents = sp.check_output(['git', 'show', '-s', '--format=%P', 'HEAD'],
                              cwd=ROOT, text=True).split()
    if parents != [args.base, args.head]:
        raise SystemExit('Expected the PR merge commit with both event parents (fetch-depth: 2)')
    os.environ['TZ'] = 'UTC'
    output = ROOT / 'out/visual-gate'
    output.mkdir(parents=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as tmp:
        base, merged = Path(tmp) / 'base', Path(tmp) / 'merge'
        export('HEAD^1', base, args.flutter)
        export('HEAD', merged, args.flutter)
        print(f'Capturing base {args.base}', flush=True)
        capture(base, output / 'base')
        print(f'Comparing merge of {args.head} against base', flush=True)
        capture(merged, output / 'merge', output / 'base')


if __name__ == '__main__':
    main()
