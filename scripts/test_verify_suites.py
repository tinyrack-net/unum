"""Check integration leaf contracts without running a suite or contacting Docker."""

import sys
import unittest
from pathlib import Path
from unittest.mock import patch

import integration_suites as suites
from module_check import browser_argv


class IntegrationSuites(unittest.TestCase):
    def setUp(self):
        self.env = {'BASE': 'http://127.0.0.1:12345', 'OUT': 'out/run {A} $B', 'STACK': 'test-stack'}

    def test_full_order_and_opt_in(self):
        expected = '''android desktop-windows desktop-linux ui-subagents ui-instructions ui-turns
            ui-history ui-context ui-drop ui-files ui-models ui-flows ui-tour ui-tour-settings
            ui-tour-settings-extra e2e queue ui-flows-phone ui-requests ui-mcp ui-browser
            ui-projects ui-motion browser vault mcp-refresh'''.split()
        self.assertEqual(suites.ORDER, expected)
        self.assertEqual(suites.SUITES, set(expected) | {'external'})
        self.assertEqual(suites.command('external', {}),
                         ['uv', 'run', '-q', 'scripts/external_check.py', '--reserved'])
        with self.assertRaisesRegex(ValueError, 'unknown suite'):
            suites.command('queue*2', {})

    def test_native_hosts(self):
        root = Path(__file__).resolve().parents[1]
        for platform, blocked in [('win32', {'desktop-linux'}), ('darwin', {'desktop-linux', 'desktop-windows'}),
                                  ('linux', {'desktop-windows'})]:
            with patch('sys.platform', platform), patch('platform.machine', return_value='arm64'), \
                    patch('subprocess.check_output') as inspect:
                for name in suites.SUITES:
                    with self.subTest(host=platform, name=name):
                        if name in blocked:
                            with self.assertRaises(ValueError):
                                suites.command(name, {})
                            continue
                        argv = suites.command(name, self.env.copy())
                        if name == 'desktop-linux':
                            self.assertIn('/arm64/', argv[-1])
                        elif name in ('android', 'desktop-windows'):
                            self.assertEqual(argv[0], sys.executable)
                            self.assertTrue((root / argv[1]).is_file())
                        else:
                            self.assertEqual(argv[:3], ['uv', 'run', '-q'])
                            self.assertTrue((root / argv[3]).is_file())
                inspect.assert_not_called()

    def test_ui_arguments_are_not_shell_words(self):
        base, out = self.env['BASE'], self.env['OUT']
        for name, args in {
            'ui-drop': ['chat_drop.py', base, 'DEV-SETUP', out],
            'ui-files': ['file_viewer.py', base, out],
            'ui-models': ['chat_models.py', base, out + '/ui-models.out'],
            'ui-motion': ['motion.py', base, out + '/ui-motion.out'],
            'ui-flows-phone': ['flows.py', base, 'DEV-SETUP', '00000000', 'phone'],
            'ui-tour-settings-extra': ['tour.py', base, 'DEV-SETUP', out, '--part', 'settings-extra'],
        }.items():
            with self.subTest(name=name):
                self.assertEqual(suites.command(name, self.env), ['uv', 'run', '-q', 'scripts/ui/' + args[0], *args[1:]])

    def test_stdio_private_cdp(self):
        tag = '0123456789ab-0123456789abcdef'
        stack = 'unum-' + tag + '-1'
        env = dict(STACK=stack, UNUM_IMAGE_TAG='verify-' + tag)
        isolated = browser_argv(env, browser=False)
        self.assertEqual(isolated[isolated.index('--network') + 1], 'none')
        self.assertNotIn('-e', isolated)
        self.assertIn('--read-only', isolated)
        self.assertIn('--cap-drop=ALL', isolated)
        args = browser_argv(env)
        self.assertEqual(args[args.index('--network') + 1], stack + '_cdp')
        self.assertEqual(args[-1], 'unum-test-module:verify-' + tag)
        self.assertIn('TEST_CDP=http://browser:9222', args)
        self.assertIn('--pull=never', args)
        self.assertFalse(set(args) & {'--mount', '--volume', '--publish', '-p', '-v', '--privileged'})
        with self.assertRaises(ValueError):
            browser_argv(dict(env, UNUM_IMAGE_TAG='other'))

    @patch('sys.platform', 'linux')
    def test_linux_adapter(self):
        with patch('platform.machine', return_value='x86_64'):
            argv = suites.command('desktop-linux', self.env)
            self.assertEqual(argv, ['xvfb-run', '-a', 'dbus-run-session', '--',
                                    'app/build/linux/x64/debug/bundle/unum'])
            self.assertEqual(self.env['UNUM_TEST_BASE'], self.env['BASE'])
            self.assertEqual(self.env['UNUM_TEST_ROOT'], str(Path(self.env['OUT']) / 'root'))
            self.assertEqual(self.env['GDK_BACKEND'], 'x11')
            self.assertEqual(self.env['UNUM_TEST_CAPSULE_XVFB'], '0')
            self.env['CAPTURE_CAPSULE'] = '1'
            suites.command('desktop-linux', self.env)
            self.assertEqual(self.env['UNUM_TEST_CAPSULE_XVFB'], '1')


if __name__ == '__main__':
    unittest.main()
