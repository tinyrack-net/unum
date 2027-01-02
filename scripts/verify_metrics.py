"""Local verification metrics. Persist command categories, never arbitrary argv."""

import json
import threading
import time

MODES = ('check', 'test', 'quick', 'iterate')
# Only fixed prefixes from verify.commands; targets may contain user input.
PREFIXES = (
    'python3 -m unittest', 'python3 scripts/verify.py test --plan', 'python3 scripts/check_queries.py', 'python3 -c',
    'bash -n', 'docker compose', 'actionlint', 'dart format', 'scripts/ui-check',
    'cargo fmt', 'cargo check', 'cargo test', 'cargo build', 'cargo clippy',
    'flutter pub get', 'flutter gen-l10n', 'flutter analyze', 'flutter test',
    'flutter build', 'scripts/native_integration.py', 'scripts/integration.py', 'scripts/capture', 'uv run -q',
)
PREPARATION = {'flutter pub get', 'flutter gen-l10n', 'flutter build', 'cargo build'}


def category(cmd):
    args = list(cmd)
    if args[:1] == ['env']:
        args = args[1:]
        while args and '=' in args[0]:
            args = args[1:]
    for prefix in PREFIXES:
        parts = prefix.split()
        if args[:len(parts)] == parts:
            return prefix
    return 'other'


class Metrics:
    def __init__(self, run, mode, tasks, deferred):
        if mode not in MODES:
            raise ValueError('Unknown verification mode')
        self.start = time.monotonic()
        self.run = run
        self.run.mkdir(parents=True, exist_ok=True)
        self.lock = threading.Lock()
        self.mode = mode
        self.selected = len(tasks)
        self.deferred = len(deferred)
        self.commands = self.failed = 0
        self.execution = self.wait = 0.0
        self.first = None

    def record(self, cmd, seconds, status, wait):
        elapsed = time.monotonic() - self.start
        name = category(cmd)
        item = dict(command=name.split(), seconds=round(seconds, 3),
                    status=status, wait_seconds=round(wait, 3))
        with self.lock:
            with (self.run / 'timings.jsonl').open('a', encoding='utf-8') as log:
                print(json.dumps(item), file=log)
            self.commands += 1
            self.failed += int(status != 0)
            self.execution += seconds
            self.wait += wait
            # A failed prerequisite is actionable; successful setup isn't a result.
            if status or name not in PREPARATION:
                if self.first is None or elapsed < self.first:
                    self.first = elapsed

    def finish(self, status):
        """Call after joining workers. Execution and wait totals can overlap."""
        with self.lock:
            summary = dict(
                mode=self.mode, status=status, selected=self.selected, deferred=self.deferred,
                commands=self.commands, failed_commands=self.failed,
                wall_seconds=round(time.monotonic() - self.start, 3),
                first_result_seconds=None if self.first is None else round(self.first, 3),
                execution_seconds=round(self.execution, 3), wait_seconds=round(self.wait, 3),
            )
            temp = self.run / 'summary.json.tmp'
            temp.write_text(json.dumps(summary) + '\n', encoding='utf-8')
            temp.replace(self.run / 'summary.json')
            return summary
