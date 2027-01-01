"""Docker-free tests of suite provisioning, isolation and teardown."""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, call, patch

import integration_stack as stacks


class StackTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.log = self.enterContext((self.root / 'suite.log').open('w+b'))
        self.env = dict(STACK='unum-one', ENVD_BIN='custom', ENV_FILE=os.devnull,
                        UNUM_IMAGE_TAG='verify-one', DATABASE_URL='')
        self.run = self.enterContext(patch.object(subprocess, 'run', side_effect=self.docker))
        self.spawn = self.enterContext(patch.object(subprocess, 'Popen', side_effect=self.fixture))
        self.http = self.enterContext(patch.object(stacks.http.client, 'HTTPConnection'))
        self.http.return_value.getresponse.return_value.status = 200
        self.sleep = self.enterContext(patch.object(stacks.time, 'sleep'))
        self.enterContext(patch.object(stacks.random, 'randrange', return_value=0))
        self.enterContext(patch.object(stacks, '_lock_path', side_effect=self.lock))
        self.processes = []
        self.commands = []
        self.fail = set()
        self.networks = b''

    def lock(self, number):
        return self.root / f'{number}.lock'

    def docker(self, args, **kwargs):
        self.assertEqual(args[0], 'docker')
        command = args[2] if args[1] == 'network' else args[1]
        if command == 'compose':
            self.assertEqual(args[3:6], ['unum-one', '--env-file', os.devnull])
            command = next(x for x in args if x in ('up', 'port', 'down'))
        self.commands.append(command)
        if command in self.fail:
            self.assertTrue(kwargs['check'])
            raise subprocess.CalledProcessError(1, args)
        result = {'ls': b'id' if self.networks else b'', 'inspect': self.networks,
                  'port': b'127.0.0.1:4567\r\n'}
        return subprocess.CompletedProcess(args, 0, result.get(command, b''))

    def fixture(self, args, **kwargs):
        process = Mock()
        process.poll.return_value = None
        self.processes.append(process)
        kwargs['stdout'].write(f'{8000 + len(self.processes)}\r\n'.encode())
        return process

    def stack(self, suite='e2e'):
        return stacks.stack(suite, 'one', self.root, self.env, self.log)

    def test_external_reserves_only_and_skips_busy_and_overlapping(self):
        self.networks = b'10.241.2.0/23\nfd00::/64\n10.241.4.128/27\n'
        with stacks.file_lock(self.lock(1)), self.stack('external') as child:
            self.assertEqual(child['NET'], '10.241.5')
            self.assertEqual(child['ENV_FILE'], os.devnull)
            self.assertEqual((self.root / 'one.stack').read_text().strip(), 'unum-one 10.241.5')
            with self.assertRaises(TimeoutError), stacks.file_lock(self.lock(5), timeout=0):
                self.fail('network not held')
        with stacks.file_lock(self.lock(5), timeout=0):
            pass
        self.assertEqual(set(self.commands), {'ls', 'inspect'})
        self.spawn.assert_not_called()

    def test_network_inspect_error_is_not_free(self):
        self.networks = b'10.0.0.0/8'
        self.fail.add('inspect')
        with self.assertRaises(subprocess.CalledProcessError), self.stack():
            self.fail('inspection failed')
        self.spawn.assert_not_called()

    def test_refresh_and_readiness_retry(self):
        conn = self.http.return_value
        conn.request.side_effect = [ConnectionResetError(), None]
        with self.stack('mcp-refresh') as child:
            self.assertEqual(child['BASE'], 'http://127.0.0.1:4567')
            self.assertEqual(child['ENVD_BIN'], 'custom')
            self.assertEqual(child['MCP_TEST_LOCAL'], 'http://127.0.0.1:8001')
            self.assertNotIn('TEST_SITE_URL', child)
            self.assertNotIn('MOCK_LLM_PORT', child)
            self.assertTrue(Path(child['OUT']).is_dir())
            self.assertIn('http://127.0.0.1:1/v1', Path(child['ENV_FILE']).read_text())
            self.assertEqual(self.spawn.call_args.args[0][-4:],
                             ['--ask-timeout', '20', '--token-ttl', '2'])
            self.assertNotIn('NET', self.env)
            self.assertEqual(conn.request.call_args_list, [call('GET', '/api/status')] * 2)
        self.assertEqual(self.commands, ['ls', 'up', 'port', 'down'])
        self.assertEqual(self.run.call_args.kwargs['timeout'], 45)
        for process in self.processes:
            process.terminate.assert_called_once()
            process.wait.assert_called_once()

    def test_desktop_keep_still_reaps_fixtures(self):
        self.env['KEEP'] = '1'
        with self.stack('desktop-windows'):
            self.assertIn('deploy/compose.browser-disabled.yaml', self.run.call_args.args[0])
            self.assertEqual(len(self.processes), 1)
            self.processes[0].wait.side_effect = [subprocess.TimeoutExpired('fixture', 3), 0]
        self.assertEqual(self.commands, ['ls', 'up', 'port'])
        self.processes[0].kill.assert_called_once()
        for process in self.processes:
            process.terminate.assert_called_once()

    def test_only_selected_fixtures_and_helpers(self):
        llm, mcp, site = 'mock_llm', 'mcp_test_server', 'browser_test_site'
        for name, scripts, helper in [
            ('vault', [], 'module'), ('queue', [llm], None), ('android', [llm], None),
            ('ui-motion', [], None), ('ui-mcp', [llm, mcp], None),
            ('ui-browser', [llm, site], None), ('browser', [site], 'module'),
            ('ui-tour', [llm], 'envd'), ('e2e', [llm, mcp, site], 'envd'),
        ]:
            with self.subTest(name=name):
                self.run.reset_mock()
                self.spawn.reset_mock()
                self.processes.clear()
                with self.stack(name) as child:
                    self.assertEqual([c.args[0][1] for c in self.spawn.call_args_list],
                                     [f'scripts/{script}.py' for script in scripts])
                    for call in self.spawn.call_args_list:
                        self.assertEqual(call.args[0][2:6], ['--port', '0', '--host', '0.0.0.0'])
                    self.assertEqual('MOCK_LLM_PORT' in child, llm in scripts)
                    self.assertEqual('MCP_TEST_URL' in child, mcp in scripts)
                    self.assertEqual('TEST_SITE_LOCAL' in child, site in scripts)
                    if llm in scripts:
                        self.assertIn('http://host.docker.internal:8001/v1', Path(child['ENV_FILE']).read_text())
                    if site in scripts:
                        self.assertEqual(child['TEST_SITE_URL'], f'http://host.docker.internal:{8000 + len(scripts)}')
                calls = [c.args[0] for c in self.run.call_args_list]
                compose = [c for c in calls if c[1] == 'compose']
                self.assertEqual(len(compose), 3)  # up, port and down share the same overlays
                for cmd in compose:
                    self.assertEqual('deploy/compose.no-cdp-test.yaml' in cmd, site not in scripts)
                    self.assertEqual('deploy/compose.browser-disabled.yaml' in cmd, site not in scripts)
                self.assertEqual([c[-1] for c in calls if c[1] == 'rm'],
                                 [f'unum-one-{helper}'] if helper else [])
                for process in self.processes:
                    process.terminate.assert_called_once()

    def test_browser_keep_removes_only_stdio_helper_and_fixture(self):
        self.env['KEEP'] = '1'
        with self.stack('browser'):
            pass
        self.assertEqual(self.commands, ['ls', 'up', 'port', 'rm'])
        self.assertEqual(self.run.call_args.args[0][-1], 'unum-one-module')
        self.processes[0].terminate.assert_called_once()

    def test_partial_fixture_start(self):
        def start(args, **kwargs):
            if self.processes:
                raise OSError('spawn')
            return self.fixture(args, **kwargs)

        self.spawn.side_effect = start
        with self.assertRaisesRegex(OSError, 'spawn'), self.stack():
            self.fail('fixture startup failed')
        self.processes[0].terminate.assert_called_once()
        self.assertNotIn('up', self.commands)

    def test_readiness_exhausted(self):
        self.http.return_value.getresponse.return_value.status = 503
        with self.assertRaisesRegex(RuntimeError, '503'), self.stack():
            self.fail('not ready')
        self.assertEqual(self.http.call_count, 9)
        self.assertEqual(self.commands, ['ls', 'up', 'port', 'rm', 'down'])

    def test_reject_non_loopback_before_probe(self):
        output = stacks._output
        def unsafe(args, env, log):
            if 'port' in args:
                return '0.0.0.0:7000'
            return output(args, env, log)
        with patch.object(stacks, '_output', unsafe), self.assertRaisesRegex(RuntimeError, 'loopback'), self.stack():
            self.fail('non-loopback endpoint accepted')
        self.http.assert_not_called()
        self.assertIn('down', self.commands)

    def test_failed_up_is_cleaned(self):
        self.fail.add('up')
        with self.assertRaises(subprocess.CalledProcessError), self.stack():
            self.fail('up failed')
        self.assertEqual(self.commands, ['ls', 'up', 'rm', 'down'])
        self.assertTrue(all(p.terminate.called for p in self.processes))

    def test_cleanup_failure(self):
        self.fail.add('down')
        with self.assertRaises(subprocess.CalledProcessError), self.stack():
            pass
        self.assertTrue(all(p.terminate.called for p in self.processes))

    def test_preserves_original_error_and_reports_cleanup(self):
        self.fail.add('down')
        with self.assertRaisesRegex(TimeoutError, 'suite') as error, self.stack():
            raise TimeoutError('suite')
        self.assertIn('cleanup failed', error.exception.__notes__[0])
        self.assertEqual(self.commands.count('up'), 1)


@unittest.skipUnless(sys.platform == 'linux', 'legacy Linux runner')
class LegacyLock(unittest.TestCase):
    def test_flock(self):
        import fcntl

        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'legacy.lock'
            with path.open('wb') as legacy:
                fcntl.flock(legacy, fcntl.LOCK_EX | fcntl.LOCK_NB)
                with self.assertRaises(TimeoutError), stacks.file_lock(path, timeout=0):
                    self.fail('legacy lock ignored')

    def test_path(self):
        self.assertEqual(stacks._lock_path(42), Path(f'/tmp/unum-{os.getuid()}-net-42.lock'))
