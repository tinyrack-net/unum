import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import ui_check as ui


class UiCheck(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name).resolve()
        self.root = self.base / '한 글 #100%'
        self.config = self.base / '.dart_tool/package_config.json'
        self.config.parent.mkdir()

    def package(self, uri):
        data = {'packages': [{'name': 'tinyrack_ui', 'rootUri': uri}]}
        self.config.write_text(json.dumps(data, ensure_ascii=False), encoding='utf-8')

    def test_package_uri(self):
        for uri in (self.root.as_uri(), '../한%20글%20%23100%25'):
            self.package(uri)
            self.assertEqual(ui.package_root(self.config), self.root)
        self.package('https://example.invalid/pkg')
        with self.assertRaises(ValueError):
            ui.package_root(self.config)

    def test_sdk_override_windows_launcher(self):
        launcher = self.root / 'bin/flutter.bat'
        launcher.parent.mkdir(parents=True)
        launcher.touch()
        with patch.dict(ui.os.environ, UNUM_FLUTTER_ROOT=str(self.root)), patch.object(ui, 'WINDOWS', True):
            self.assertEqual(ui.flutter_sdk(), launcher)

    def test_key_tracks_checker_sdk_and_dependencies(self):
        self.package(self.root.as_uri())
        for name in ('pubspec.yaml', 'bin/tinyrack_ui_check.dart',
                     'lib/tinyrack_ui_check.dart', 'lib/src/check/rule.dart'):
            source = self.root / name
            source.parent.mkdir(parents=True, exist_ok=True)
            source.touch()

        def key(version=b'v1'):
            return ui.cache_key(self.root, self.config, self.base, version)

        initial = key()
        self.assertEqual(initial, key())
        self.assertNotEqual(initial, key(b'v2'))
        source.write_bytes(b'changed')
        changed = key()
        self.assertNotEqual(initial, changed)
        self.config.write_bytes(b'{}')
        self.assertNotEqual(changed, key())

    @patch('ui_check.subprocess.run')
    def test_atomic_publish_and_reuse(self, run):
        def compile_exe(argv, **kwargs):
            tmp = argv[-1]
            tmp.write_bytes(b'compiled')
            tmp.chmod(0o700)

        args = (self.base, 'abc', ['dart'], {})
        run.side_effect = subprocess.CalledProcessError(1, 'dart')
        with self.assertRaises(subprocess.CalledProcessError):
            ui.compile_once(*args)
        self.assertFalse(list(self.base.glob('tinyrack_ui_check-*')))
        run.side_effect = compile_exe
        exe = ui.compile_once(*args)
        self.assertEqual(ui.compile_once(*args), exe)
        self.assertEqual(run.call_count, 2)
        exe.write_bytes(b'')
        self.assertEqual(ui.compile_once(*args).read_bytes(), b'compiled')
        self.assertEqual(run.call_count, 3)
