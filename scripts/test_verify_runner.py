import contextlib
import io
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import verify_runner as runner
from verify import commands
from verify_host import postgres_fixture


class Runner(unittest.TestCase):
    def setUp(self):
        self.enterContext(contextlib.redirect_stdout(io.StringIO()))
        self.enterContext(patch.object(runner, 'lease', lambda k: contextlib.nullcontext(0.1)))
        self.stamp = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'stamp'
        self.enterContext(patch.object(runner, 'STAMP', self.stamp))
        self.inputs = self.enterContext(patch.object(runner, 'flutter_inputs', return_value='resolved'))
        from verify_host import native
        self.enterContext(patch.object(runner, 'native', lambda cmd: (cmd, {})
                                if cmd[0] in ('scripts/integration.py', 'flutter') else native(cmd)))
        self.run = self.enterContext(patch.object(runner.sp, 'run'))
        self.run.return_value.returncode = 0
        self.metrics = Mock()
        self.rust = ('.', ['cargo', 'test'])
        self.test = ('app', ['flutter', 'test', 'test/loading_test.dart'])
        self.suite = ('.', ['scripts/integration.py', 'e2e'])

    def test_workspace_requires_a_private_test_cluster(self):
        cmd = ['cargo', 'test', '--workspace']
        with patch.object(sys, 'platform', 'linux'):
            with self.assertRaises(RuntimeError):
                postgres_fixture(cmd, {'DATABASE_URL': 'unused'})
            wrapped = postgres_fixture(cmd, {'UNUM_TEST_PG_ROOT': '/fixture/usr'})
            self.assertEqual(wrapped, [sys.executable, '-B', 'tools/pg-capsule-fixture/workspace.py',
                                       '--root', '/fixture/usr', '--', *cmd])
            self.assertEqual(postgres_fixture(cmd, {'UNUM_TEST_CLUSTER_URL': 'fixture'}), cmd)
        with patch.object(sys, 'platform', 'win32'), self.assertRaises(RuntimeError):
            postgres_fixture(cmd, {'UNUM_TEST_PG_ROOT': 'unsupported'})

    def test_deps_only_reused_after_stable_success(self):
        def repeat():
            runner.execute([self.test], self.metrics, quick=True)
            return '--no-pub' in self.run.call_args.args[0]

        self.run.return_value.returncode = 1
        self.assertFalse(repeat())
        self.assertFalse(self.stamp.exists())
        self.run.return_value.returncode = 0
        self.assertFalse(repeat())
        self.assertTrue(repeat())
        self.inputs.return_value = 'changed'
        self.assertFalse(repeat())
        self.inputs.side_effect = ['before', 'after']
        self.assertFalse(repeat())
        self.assertEqual(self.stamp.read_text(), 'changed')
        self.assertNotIn('--no-pub', self.test[1])

    def test_overlapping_checks_join_before_integration(self):
        barrier = threading.Barrier(2, timeout=3)
        finished = []

        def run(cmd, **kwargs):
            if cmd == self.suite[1]:
                self.assertCountEqual(finished, ['cargo', 'flutter'])
            else:
                barrier.wait()
                finished.append(cmd[0])
            return Mock(returncode=0)

        self.run.side_effect = run
        self.assertEqual(runner.execute([self.rust, self.test, self.suite], self.metrics), 0)
        self.assertEqual(self.run.call_count, 3)

    def test_failure_propagates_and_blocks_suite(self):
        self.run.return_value.returncode = 7
        self.assertEqual(runner.execute([self.rust, self.test, self.suite], self.metrics), 7)
        self.assertNotIn(self.suite[1], [c.args[0] for c in self.run.call_args_list])
        self.assertEqual(runner.execute([self.rust, self.test], self.metrics, serial=True), 7)
        self.assertEqual(self.run.call_args.args[0], self.rust[1])

    def test_only_accounts_builds_a_server(self):
        # Check both plans independently of SDK artifacts in this checkout.
        with patch('verify.PACKAGE_CONFIG', Mock(**{'exists.return_value': False})), \
                patch('verify.L10N', Mock(**{'exists.return_value': False})):
            self.assertEqual(list(commands(['flutter:all'], False)), [
                ('app', ['flutter', 'pub', 'get', '--enforce-lockfile']),
                ('app', ['flutter', 'gen-l10n']),
                ('app', ['flutter', 'test']),
            ])
        self.enterContext(patch('verify.PACKAGE_CONFIG', Mock(**{'exists.return_value': True})))
        self.enterContext(patch('verify.L10N', Mock(**{'exists.return_value': True})))
        widgets = list(commands(['flutter:all'], False))
        self.assertEqual(widgets, [('app', ['flutter', 'test'])])
        self.assertEqual(runner.resources(widgets[0][1]), ('flutter',))
        plan = list(commands(['accounts', 'flutter:all'], False))
        self.assertEqual(sum(cmd[:2] == ['cargo', 'build'] for _, cmd in plan), 1)
        runner.execute(plan, self.metrics)
        self.assertIsNone(self.run.call_args.kwargs['env'])
        self.assertEqual([c.args[0] for c in self.run.call_args_list], [runner.native(cmd)[0] for _, cmd in plan])

    def test_combined_gate_and_standalone_gate(self):
        for tasks, tail in [(['surfaces'], ['--surfaces-only']),
                            (['surfaces', 'capture:chat.new'], ['chat.new', '--surfaces']),
                            (['capture:chat.new'], ['chat.new'])]:
            self.assertEqual(list(commands(tasks, False))[-1], ('.', ['scripts/capture', *tail]))

    def test_single_server_lease_spans_all_consumers(self):
        events = []

        @contextlib.contextmanager
        def lease(resource):
            events.append('acquire ' + resource)
            yield 0
            events.append('release ' + resource)

        def run(cmd, **kwargs):
            events.append(cmd[0])
            return Mock(returncode=0)

        self.run.side_effect = run
        with patch.object(runner, 'lease', lease):
            runner.execute(list(commands(['accounts', 'flutter:all'], False)), self.metrics)
        self.assertEqual(events[events.index('acquire rust'):], [
            'acquire rust', 'cargo', 'uv', 'uv', 'release rust',
            'acquire flutter', 'flutter', 'release flutter',
        ])


class Benchmark(unittest.TestCase):
    def test_includes_wrapper_time_and_stops_on_failure(self):
        import verify_bench as bench
        with patch.object(bench.subprocess, 'run') as call, \
                patch.object(bench.time, 'monotonic', side_effect=[0, 1, 2, 6, 10, 12]):
            result = bench.run('mixed', 3)
        self.assertEqual(result, dict(scenario='mixed', samples=[1, 4, 2], p50=2, p90=4))
        call.assert_called_with([sys.executable, 'scripts/verify.py', 'test', 'rust:unum-proto', 'flutter:loading'], check=True)
        failure = bench.subprocess.CalledProcessError(1, 'scripts/test')
        with patch.object(bench.subprocess, 'run', side_effect=failure) as call:
            with self.assertRaises(bench.subprocess.CalledProcessError):
                bench.run('quick', 3)
            self.assertEqual(call.call_count, 1)
