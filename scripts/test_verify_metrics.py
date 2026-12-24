import io
import json
import runpy
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

from verify_metrics import Metrics


class VerificationMetrics(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.run = self.root / 'out/runs/example'

    def summary(self):
        return json.loads((self.run / 'summary.json').read_text())

    def timings(self):
        return [json.loads(line) for line in (self.run / 'timings.jsonl').read_text().splitlines()]

    def test_first_result_ignores_successful_setup_and_includes_wait(self):
        with patch('verify_metrics.time.monotonic', side_effect=[100, 102, 105, 106, 107]):
            metrics = Metrics(self.run, 'quick', ['dart'], ['browser'])
            metrics.record(['flutter', 'pub', 'get'], 2, 0, 0)
            metrics.record(['flutter', 'test'], 2, 0, 1)
            metrics.record(['cargo', 'test'], 5, 1, 1)
            metrics.finish(1)
        self.assertEqual(self.summary(), dict(
            mode='quick', status=1, selected=1, deferred=1, commands=3, failed_commands=1,
            wall_seconds=7, first_result_seconds=5, execution_seconds=9, wait_seconds=2,
        ))
        self.assertEqual(self.timings()[1], dict(
            command=['flutter', 'test'], seconds=2, status=0, wait_seconds=1,
        ))

    def test_empty_run_and_failed_setup(self):
        metrics = Metrics(self.run, 'check', [], [])
        metrics.finish(0)
        self.assertIsNone(self.summary()['first_result_seconds'])
        metrics = Metrics(self.run / 'failure', 'test', ['accounts'], [])
        metrics.record(['cargo', 'build'], 0, 2, 0)
        self.assertIsNotNone(metrics.finish(2)['first_result_seconds'])

    def test_no_environment_arguments_paths_or_task_names(self):
        metrics = Metrics(self.run, 'test', ['private'], ['/private'])
        metrics.record(['env', 'PRIVATE=private', 'python3', '-m', 'unittest', '/private'], 1, 0, 0)
        metrics.record(['/private/tool', '--private'], 1, 0, 0)
        metrics.record(['python3', '-c', 'private'], 1, 0, 0)
        metrics.finish(0)
        for file in self.run.iterdir():
            self.assertNotIn('private', file.read_text().lower())
        self.assertEqual(self.timings()[0]['command'], ['python3', '-m', 'unittest'])

    def test_parallel_writers(self):
        metrics = Metrics(self.run, 'check', ['scripts'], [])
        with ThreadPoolExecutor(max_workers=8) as pool:
            list(pool.map(lambda n: metrics.record(['bash', '-n'], n, n % 2, 0.5), range(80)))
        metrics.finish(1)
        self.assertEqual(sorted(t['seconds'] for t in self.timings()), list(range(80)))
        self.assertEqual(self.summary()['failed_commands'], 40)
        self.assertEqual(self.summary()['execution_seconds'], sum(range(80)))
        self.assertEqual(self.summary()['wait_seconds'], 40)

    def test_stats_all_worktrees_legacy_and_nearest_rank(self):
        other = self.root / 'other tree'
        for i in range(1, 11):
            root = self.root if i <= 5 else other
            run = root / 'out/runs' / str(i)
            with patch('verify_metrics.time.monotonic', side_effect=[0, i]):
                Metrics(run, 'quick', [], []).finish(0)
        Metrics(self.run, 'quick', [], []).finish(1)
        Metrics(self.run.parent / 'check', 'check', [], []).finish(2)
        (self.run / 'timings').write_text('ui-mcp-3 1 0\ninvalid x 0\n')
        (self.run / 'timings.jsonl').write_text(
            '{"command":["cargo","test"],"seconds":2,"status":0}\n{}\n{')
        capture = self.root / 'out/captures/scene'
        capture.mkdir(parents=True)
        (capture / 'manifest.json').write_text('{"cache":"hit","seconds":3}')
        broken = self.run.parent / 'partial'
        broken.mkdir()
        (broken / 'summary.json').write_text('{')
        output = io.StringIO()
        with patch('subprocess.run') as git, patch('sys.argv', ['stats', '--all']), redirect_stdout(output):
            git.return_value.stdout = f'worktree {self.root}\n\nworktree {other}\n'
            runpy.run_path(str(Path(__file__).with_name('stats')))
        rows = [' '.join(line.split()) for line in output.getvalue().splitlines()]
        self.assertIn('2 worktree(s)', rows)
        self.assertIn('quick 10 1 wall 10 5.000s 9.000s', rows)
        self.assertIn('check 0 1 wall 0 - -', rows)
        self.assertIn('first_result 0 - -', rows)
        self.assertIn('Web capture cache hits: 1/1 (100%)', rows)
        self.assertIn('ui-mcp 1.0s 1.0s 1 0', rows)
        self.assertIn('cargo test 2.0s 2.0s 1 0', rows)
