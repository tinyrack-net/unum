import os
import sys
import unittest
from unittest.mock import patch

from verify_host import native


class NativeHost(unittest.TestCase):
    def test_python_and_env_are_not_unix_commands(self):
        cmd, env = native(['env', 'UNUM_LOCAL_DISCOVERY=1', 'python3', '-m', 'unittest'])
        self.assertEqual(cmd, [sys.executable, '-m', 'unittest'])
        self.assertEqual(env, {'UNUM_LOCAL_DISCOVERY': '1'})
        self.assertEqual(native(['scripts/ui-check', '--strict'])[0],
                         [sys.executable, 'scripts/ui_check.py', '--strict'])

    def test_capture_does_not_need_shell(self):
        cmd, env = native(['scripts/capture', 'chat.new', '--surfaces'])
        self.assertEqual(cmd, ['uv', 'run', '-q', 'scripts/ui/capture.py', 'chat.new', '--surfaces'])
        self.assertEqual(env['UNUM_CAPTURE_PATH'], os.environ['PATH'])

    def test_windows_launchers(self):
        with patch('verify_host.shutil.which', side_effect=lambda name: 'C:/my sdk/' + name):
            for name in ('dart', 'flutter'):
                cmd, _ = native([name, 'test', '--plain-name=한글 test'], windows=True)
                self.assertEqual(cmd, ['C:/my sdk/' + name + '.bat', 'test', '--plain-name=한글 test'])
        with self.assertRaises(SystemExit):
            native(['flutter', 'test', '--plain-name=a&b'], windows=True)
