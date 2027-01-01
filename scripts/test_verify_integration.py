"""Exercise the complete runner with fake command and stack boundaries only."""
import contextlib
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import integration as runner
from verify_host import native


class Orchestration(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('integration.pin_engine'))
        self.enterContext(contextlib.redirect_stdout(io.StringIO()))
        self.enterContext(contextlib.chdir(self.enterContext(tempfile.TemporaryDirectory())))
        self.enterContext(patch.dict(os.environ, KEEP='', COMPOSE_PROJECT_NAME='other',
                                    DATABASE_URL='unused', LLM_MODEL='unused', AWS_REGION='unused',
                                    MCP_TEST_URL='unused', TEST_SITE_LOCAL='unused', MOCK_LLM_PORT='unused'))
        self.docker = self.enterContext(patch.object(subprocess, 'run'))
        self.docker.return_value.returncode = 0
        self.logs = []

        @contextlib.contextmanager
        def fake_stack(name, ident, root, env, log):
            self.logs.append((ident, root, env))
            yield dict(env, BASE='http://127.0.0.1:7777', OUT=str(root / ident))

        self.enterContext(patch.object(runner, 'stack', fake_stack))

    def test_plan_and_host_policy(self):
        self.assertEqual(native(['scripts/integration.py', 'queue'])[0],
                         [sys.executable, 'scripts/integration.py', 'queue'])
        for host in ['win32', 'darwin', 'linux']:
            with patch.object(sys, 'platform', host):
                self.assertEqual(runner.selection(['queue*2', 'ui-mcp'], False),
                                 (['queue', 'queue', 'ui-mcp'], []))
                with patch('platform.machine', return_value='x86_64'):
                    names, skipped = runner.selection([], True)
                    self.assertIn('android', names)
                    self.assertIn('browser', names)
                    self.assertEqual('desktop-windows' in names, host == 'win32')
                    self.assertEqual('desktop-linux' in names, host == 'linux')
                    self.assertEqual(len(names) + len(skipped), len(runner.ORDER))
                    self.assertEqual(runner.selection(['queue', 'external'], False)[0], ['queue', 'external'])
        self.docker.assert_not_called()

    def test_reject_empty_malformed_and_mixed(self):
        for targets, full in [([], False), (['queue*0'], False), (['queue;echo'], False),
                              (['queue'], True), (['../queue'], False)]:
            with self.assertRaises(ValueError):
                runner.selection(targets, full)
        for value in ['-1', '0', '1.5']:
            with patch.dict(os.environ, JOBS=value), self.assertRaises(ValueError):
                runner.jobs(3)
        with patch.dict(os.environ, JOBS=''):
            self.assertEqual(runner.jobs(5), 5)
        with patch.dict(os.environ, JOBS='2'):
            self.assertEqual(runner.jobs(5), 2)

    def test_fanout_scopes_and_timings(self):
        self.assertEqual(runner.execute(['queue', 'queue', 'ui-mcp'], False, 3), 0)
        self.assertEqual({x[0] for x in self.logs}, {'queue-1', 'queue-2', 'ui-mcp'})
        self.assertEqual(len({x[2]['STACK'] for x in self.logs}), 3)
        self.assertEqual(len({x[2]['UNUM_IMAGE_TAG'] for x in self.logs}), 1)
        ident, root, env = self.logs[0]
        self.assertEqual(env['DATABASE_URL'], '')
        self.assertEqual(Path(env['UNUM_COMPOSE_EMPTY']).read_bytes(), b'')
        self.assertIn(env['UNUM_COMPOSE_EMPTY'], self.docker.call_args_list[0].args[0])
        for key in ('COMPOSE_PROJECT_NAME', 'LLM_MODEL', 'AWS_REGION',
                    'MCP_TEST_URL', 'TEST_SITE_LOCAL', 'MOCK_LLM_PORT'):
            self.assertNotIn(key, env)
        self.assertEqual((root / 'owner').read_text().strip(), runner.worktree_id())
        self.assertEqual(len((root / 'timings').read_text().splitlines()), 4)
        self.assertEqual(self.docker.call_count, 5)
        for call in self.docker.call_args_list:
            self.assertNotIn(call.args[0][0], ('bash', 'sh'))
            self.assertFalse(call.kwargs.get('shell'))
        self.assertTrue(self.docker.call_args.args[0][-1].endswith(env['UNUM_IMAGE_TAG']))

    def test_image_cleanup_matches_mixed_build_even_with_repeats(self):
        for names, images in [
            (['queue', 'external', 'vault'], ['server', 'test-module']),
            (['ui-mcp', 'ui-tour'], ['server', 'test-envd']),
            (['browser', 'queue', 'browser'], ['server', 'browser', 'test-module']),
            (['e2e', 'ui-browser', 'browser'], ['server', 'browser', 'test-envd', 'test-module']),
        ]:
            with self.subTest(names=names):
                self.docker.reset_mock()
                self.assertEqual(runner.execute(names, False, 2), 0)
                tag = self.logs[-1][2]['UNUM_IMAGE_TAG']
                removed = [c.args[0][-1] for c in self.docker.call_args_list
                           if c.args[0][:3] == ['docker', 'image', 'rm']]
                self.assertEqual(removed, [f'unum-{image}:{tag}' for image in images])

    def test_build_failure_stops_before_stacks(self):
        self.docker.side_effect = [subprocess.CalledProcessError(7, 'build'),
                                   subprocess.CompletedProcess([], 0)]
        self.assertNotEqual(runner.execute(['queue'], False, 1), 0)
        self.assertFalse(self.logs)
        self.assertEqual(self.docker.call_count, 2)
        self.assertTrue(self.docker.call_args.args[0][-1].startswith('unum-server:'))

    def test_failed_suite_not_retried_and_keep_preserves_images(self):
        self.docker.side_effect = [subprocess.CompletedProcess([], 0), subprocess.CalledProcessError(3, 'uv')]
        with patch.dict(os.environ, KEEP='1'):
            self.assertEqual(runner.execute(['queue'], False, 1), 1)
        self.assertEqual(self.docker.call_count, 2)
        self.assertEqual((self.logs[0][1] / '.failed').read_text(), 'queue\n')
