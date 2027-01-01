"""Exercise native builds with fake compilers and real temporary copies only."""

import io
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import native_build
from verify_host import native


class NativeBuild(unittest.TestCase):
    def setUp(self):
        self.repo = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.root = self.repo / 'run one'
        self.log = io.BytesIO()
        self.enterContext(patch.object(native_build, 'REPO', self.repo))
        self.enterContext(patch('sys.platform', 'linux'))
        self.enterContext(patch('verify_host.shutil.which', return_value=None))
        self.enterContext(patch('native_build.native', side_effect=lambda cmd: native(cmd, windows=False)))
        self.run_cmd = self.enterContext(patch('native_build.subprocess.run'))

    def artifact(self, name):
        path = self.repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b'first')
        return path

    def prepare(self, names, env=None):
        return native_build.prepare(names, self.root, env or {}, self.log)

    def commands(self):
        return [call.args[0] for call in self.run_cmd.call_args_list]

    def test_windows_server_only_and_relative_target(self):
        source = self.artifact('cargo dir/debug/unum-server.exe')
        env = {'CARGO_TARGET_DIR': 'cargo dir', 'UNUM_TEST_WEB': 'stale'}
        with patch('sys.platform', 'win32'):
            result = self.prepare(['desktop-windows', 'queue*2', 'mock-envd'], env)
        self.assertEqual(self.commands(), [['cargo', 'build', '--locked', '-p', 'unum-core']])
        self.assertEqual(self.run_cmd.call_args.kwargs['cwd'], self.repo)
        self.assertEqual(result['CARGO_TARGET_DIR'], 'cargo dir')
        self.assertNotIn('UNUM_TEST_WEB', result)
        self.assertEqual(env, {'CARGO_TARGET_DIR': 'cargo dir', 'UNUM_TEST_WEB': 'stale'})
        source.write_bytes(b'next')
        server = Path(result['UNUM_TEST_SERVER'])
        self.assertTrue(server.is_relative_to(self.root))
        self.assertEqual(server.name, 'unum-server.exe')
        self.assertEqual(server.read_bytes(), b'first')

    def test_static_build_and_later_mixed_run_have_independent_web_trees(self):
        output = self.repo / 'app/build/native-profile'
        for name in ('index.html', 'main.dart.js', 'flutter_bootstrap.js', 'assets/icon'):
            self.artifact(output / name)
        result = self.prepare(['ui-models*2', 'ui-motion'], {'UNUM_TEST_SERVER': 'stale'})
        self.assertNotIn('UNUM_TEST_SERVER', result)
        self.assertEqual(self.commands(), [
            ['flutter', 'pub', 'get', '--enforce-lockfile'], ['flutter', 'gen-l10n'],
            ['flutter', 'build', 'web', '--profile', '--no-pub', '--no-web-resources-cdn',
             '--no-wasm-dry-run', '-t', 'lib/main.dart', '-o', str(output)],
        ])
        for call in self.run_cmd.call_args_list:
            self.assertEqual(call.kwargs['cwd'], self.repo / 'app')
            self.assertIs(call.kwargs['stdout'], self.log)
            self.assertEqual(call.kwargs['stderr'], subprocess.STDOUT)
            self.assertTrue(call.kwargs['check'])
        first = Path(result['UNUM_TEST_WEB'])
        self.assertEqual(first, self.root / 'web')
        (output / 'assets/icon').write_bytes(b'next')
        self.artifact('target/debug/unum-server')
        self.root = self.repo / 'run two'
        second = self.prepare(['ui-files', 'ui-models'])
        self.assertIn('UNUM_TEST_SERVER', second)
        self.assertNotIn('CARGO_TARGET_DIR', second)
        self.assertEqual((Path(second['UNUM_TEST_WEB']) / 'assets/icon').read_bytes(), b'next')
        self.assertEqual((first / 'assets/icon').read_bytes(), b'first')

    def test_vault_and_linux_bundle(self):
        target = self.repo / 'custom'
        for binary in ('debug/unum-server', 'debug/examples/module_check', 'release/envd'):
            self.artifact(target / binary)
        result = self.prepare(['vault*2', 'desktop-linux'], {'CARGO_TARGET_DIR': str(target)})
        self.assertEqual(self.commands()[:3], [
            ['cargo', 'build', '--locked', '-p', 'unum-core'],
            ['cargo', 'build', '--locked', '-p', 'unum-core', '--example', 'module_check'],
            ['cargo', 'build', '--locked', '--release', '-p', 'envd'],
        ])
        self.assertEqual(self.commands()[-1], ['flutter', 'build', 'linux', '--debug', '-t',
                                               'integration_test/desktop_test.dart'])
        child = self.run_cmd.call_args.kwargs['env']
        self.assertNotIn('UNUM_SERVER', child)
        self.assertNotIn('UNUM_TEST_SERVER', child)
        for path in (child['UNUM_ENVD'], result['UNUM_TEST_MODULE'], result['UNUM_TEST_SERVER']):
            self.assertTrue(Path(path).is_relative_to(self.root))
            self.assertEqual(Path(path).read_bytes(), b'first')
        self.assertNotIn('UNUM_ENVD', result)
        self.assertNotIn('UNUM_TEST_WEB', result)

    def test_unknown_suite_fails_before_execution(self):
        with self.assertRaises(ValueError):
            self.prepare(['queue', 'unknown'])
        self.run_cmd.assert_not_called()

    def test_reject_shared_cargo_target(self):
        with self.assertRaisesRegex(ValueError, 'private CARGO_TARGET_DIR'):
            self.prepare(['queue'], {'CARGO_TARGET_DIR': str(self.repo.parent)})
        self.run_cmd.assert_not_called()

    def test_failure_does_not_publish_stale_server(self):
        self.artifact('target/debug/unum-server')
        self.run_cmd.side_effect = subprocess.CalledProcessError(1, 'cargo')
        with self.assertRaises(subprocess.CalledProcessError):
            self.prepare(['mock-envd'])
        self.assertFalse(self.root.exists())
