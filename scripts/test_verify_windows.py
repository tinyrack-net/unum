"""Contract tests only: never invoke an SDK, taskkill or a desktop executable."""

import io
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch

import windows_native as win


class WindowsDesktop(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='verification tree ')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.app = self.root / 'app'
        self.out = self.root / 'suite output'
        self.target = self.root / 'cargo target'
        self.bundle = self.app / 'build/windows/x64/runner/Debug'
        self.bundle.mkdir(parents=True)
        for name in ('unum.exe', 'unum-server.exe', 'envd.exe'):
            (self.bundle / name).touch()
        for name in ('debug/unum-server.exe', 'release/envd.exe'):
            path = self.target / name
            path.parent.mkdir(parents=True)
            path.touch()
        self.env = dict(BASE='http://127.0.0.1:17200', OUT=str(self.out), MOCK_LLM_PORT='17300',
                        CARGO_TARGET_DIR='cargo target', UNUM_ENVD='wrong', UNUM_SERVER='wrong',
                        UNUM_TEST_ROOT='wrong', UNUM_TEST_BASE='wrong', LLM_BASE_URL='wrong',
                        DATABASE_URL='wrong', DART_DEFINES='wrong', PATH='host tools')
        self.enterContext(patch('sys.stdout', new_callable=io.StringIO))
        self.enterContext(patch.object(win, 'ROOT', self.root))
        self.enterContext(patch('windows_native.platform.machine', return_value='AMD64'))
        self.enterContext(patch('verify_host.shutil.which', side_effect=lambda name: 'SDK path/' + name))
        self.popen = self.enterContext(patch('windows_native.subprocess.Popen', side_effect=self.launch))
        self.kill = self.enterContext(patch('windows_native.subprocess.run'))
        self.result = 0
        self.output = b'windows turns\r\nok   desktop test\r\n'

    def launch(self, argv, **kwargs):
        process = Mock()
        process.wait.return_value = 0
        if kwargs['stdout'] is not None:
            kwargs['stdout'].write(self.output)
            process.wait.return_value = self.result
        return process

    def test_native_build_and_isolated_run(self):
        before = self.env.copy()
        self.assertEqual(win.desktop(self.env), 0)
        self.assertEqual(self.env, before)
        calls = self.popen.call_args_list
        self.assertEqual([call.args[0] for call in calls], [
            ['cargo', 'build', '--release', '-p', 'envd'], ['cargo', 'build', '-p', 'unum-core'],
            ['SDK path/flutter.bat', 'pub', 'get'],
            ['SDK path/flutter.bat', 'build', 'windows', '--debug', '-t', 'integration_test/desktop_test.dart'],
            [str(self.bundle / 'unum.exe')],
        ])
        self.assertEqual([c.kwargs['cwd'] for c in calls], [self.root] * 2 + [self.app] * 3)
        build = calls[3].kwargs['env']
        self.assertEqual(build['UNUM_SERVER'], str(self.target / 'debug/unum-server.exe'))
        self.assertEqual(build['UNUM_ENVD'], str(self.target / 'release/envd.exe'))
        self.assertNotIn('DART_DEFINES', build)
        child = calls[-1].kwargs['env']
        self.assertNotIn('wrong', child.values())
        self.assertEqual(child['UNUM_TEST_BASE'], self.env['BASE'])
        self.assertEqual(child['MOCK_LLM_PORT'], '17300')
        self.assertEqual(child['OUT'], str(self.out))
        self.assertEqual(child['USERPROFILE'], child['UNUM_TEST_ROOT'])
        self.assertEqual(child['HOME'], child['UNUM_TEST_ROOT'])
        for key in ('UNUM_TEST_ROOT', 'TEMP', 'TMP', 'APPDATA', 'LOCALAPPDATA'):
            self.assertEqual(Path(child[key]).parent, self.out)
        self.assertEqual((self.out / 'desktop-test.log').read_bytes(), self.output)
        self.assertTrue(all(not c.kwargs.get('shell') for c in calls))

    def test_reject_invalid_fixture_before_build(self):
        for key, value in [('BASE', 'http://localhost:123'), ('BASE', 'http://127.0.0.1:65536'),
                           ('BASE', self.env['BASE'] + '/path'), ('MOCK_LLM_PORT', '0'),
                           ('MOCK_LLM_PORT', '65536'), ('MOCK_LLM_PORT', '12&echo'),
                           ('OUT', ''), ('OUT', 'relative')]:
            with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                win.desktop({**self.env, key: value})
        self.out.mkdir()
        (self.out / 'desktop-test.log').write_bytes(self.output)
        with self.assertRaises(ValueError):
            win.desktop(self.env)
        self.popen.assert_not_called()

    def test_wrong_bundle_never_falls_back(self):
        (self.bundle / 'unum.exe').rename(self.app / 'unum.exe')
        with self.assertRaisesRegex(RuntimeError, 'bundle'):
            win.desktop(self.env)
        self.assertEqual(self.popen.call_count, 4)

    def test_build_error_stops_before_launch(self):
        self.popen.side_effect = None
        self.popen.return_value.wait.return_value = 1
        with self.assertRaisesRegex(RuntimeError, 'envd'):
            win.desktop(self.env)
        self.popen.assert_called_once()

    def test_zero_without_marker_fails(self):
        self.output = b'not ok   desktop test\n'
        with self.assertRaisesRegex(RuntimeError, 'missing success marker'):
            win.desktop(self.env)

    def test_marker_does_not_hide_bad_exit(self):
        self.result = 9
        self.assertEqual(win.desktop(self.env), 9)

    def test_timeout_kills_only_owned_tree(self):
        process = Mock(pid=321)
        process.poll.return_value = None
        process.wait.side_effect = [0] * 4 + [subprocess.TimeoutExpired('app', 120), 1]
        self.popen.side_effect = None
        self.popen.return_value = process
        with patch.dict(os.environ, SystemRoot=str(self.root)), self.assertRaises(subprocess.TimeoutExpired):
            win.desktop(self.env)
        self.assertEqual(process.wait.call_args_list[4].kwargs['timeout'], 120)
        self.kill.assert_called_once_with([str(self.root / 'System32/taskkill.exe'), '/PID', '321', '/T', '/F'],
                                          timeout=15, check=True)
        process.kill.assert_called_once()

    def test_overall_timeout_does_not_start_another_step(self):
        with patch('windows_native.time.monotonic', side_effect=[0, 1, 1201]):
            with self.assertRaisesRegex(RuntimeError, 'overall timeout'):
                win.desktop(self.env)
        self.popen.assert_called_once()

    def test_wrong_host(self):
        with patch('windows_native.sys.platform', 'linux'):
            self.assertEqual(win.main(), 2)
        self.popen.assert_not_called()
