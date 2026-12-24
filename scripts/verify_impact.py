"""Optional Dart impact telemetry only. Never feed estimates back into selection."""

import json
import re
import subprocess as sp
import sys
from pathlib import Path

from verify_host import native


HUNK = re.compile(rb'^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@', re.M)
FIELDS = ('lines', 'declarations', 'symbols', 'candidates', 'tests', 'unknown', 'unknownTests')


def _git(*args):
    return sp.check_output(['git', '--literal-pathspecs', *args], stderr=sp.PIPE, timeout=10)


def _changes(files, base):
    # Match verify.changed: compare merge-base directly to the working tree.
    # Index-only coordinates would be wrong after further unstaged edits.
    if not base:
        refs = _git('for-each-ref', '--format=%(refname)', 'refs/heads/main').splitlines()
        base = 'main' if b'refs/heads/main' in refs else 'HEAD'
    ancestor = _git('merge-base', '--', base, 'HEAD').decode().strip()
    untracked = set(_git('ls-files', '--others', '--exclude-standard', '-z').decode().split('\0'))
    changes = {}
    for name in files:
        if name in untracked:
            changes[name] = None  # whole file (no diff hunks)
            continue
        diff = _git('diff', '--no-ext-diff', '--no-textconv', '--no-color', '--no-renames',
                    '-U0', '--inter-hunk-context=0', ancestor, '--', name)
        # Keep zero-length ranges: deleted declarations cannot be inferred
        # from the adjacent surviving line. Empty diffs are also unknown.
        changes[name] = [[int(start), int(count or b'1')] for start, count in HUNK.findall(diff)]
    return changes


def _measure(changes):
    cmd, _ = native(['dart', 'tool/verify_impact.dart'])
    result = sp.run(cmd, cwd='app', input=json.dumps(changes).encode(), capture_output=True,
                    check=True, timeout=30)
    counts = json.loads(result.stdout)
    if not isinstance(counts, dict) or any(type(counts.get(k)) is not int or counts[k] < 0 for k in FIELDS):
        raise ValueError('invalid impact counts')
    return ' '.join(f'{key}={counts[key]}' for key in FIELDS)


def observe(files, base=None):
    """Print only aggregate estimates for app Dart files, preserving the plan."""
    try:
        dart = {Path(f).as_posix() for f in files}
        dart = {f for f in dart if f.startswith('app/') and f.endswith('.dart') and '..' not in Path(f).parts}
        if not dart:
            return
        changes = _changes(dart, base)
        counts = _measure(changes)
    except (Exception, SystemExit) as error:  # native() can reject a foreign SDK with SystemExit
        print(f'Impact unavailable ({type(error).__name__}); check Git base, native Dart SDK and '
              'existing app dependencies. Selection unchanged.', file=sys.stderr)
        return
    libraries = sum(f.startswith('app/lib/') for f in dart)
    new = sum(v is None for v in changes.values())
    print(f'Impact (estimate only): files={len(dart)} lib={libraries} untracked={new} {counts}')
