"""Offline packaging checks: no SDK download, CEF or desktop compiler needed."""
import hashlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'native/browser'))
import bundle
import sdk


class BrowserBundle(unittest.TestCase):
    def test_all_desktop_targets_have_verified_runtime_layouts(self):
        targets = {'windows-amd64', 'windows-arm64', 'linux-amd64', 'linux-arm64', 'darwin-arm64'}
        self.assertEqual(set(bundle.LOCK['platforms']), targets)
        for target in targets:
            with self.subTest(target=target), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                paths = list(bundle.required(target))
                for name in paths:
                    file = root / name
                    file.parent.mkdir(parents=True, exist_ok=True)
                    file.write_bytes(b'fixture')
                    file.chmod(0o755)
                bundle.check(target, root)
                korean = next(path for path in paths if path.name == 'ko.pak' or 'ko.lproj' in path.parts)
                (root / korean).write_bytes(b'')
                with self.assertRaises(ValueError):
                    bundle.check(target, root)
                (root / korean).write_bytes(b'fixture')
                (root / paths[0]).write_bytes(b'')
                with self.assertRaises(ValueError):
                    bundle.check(target, root)

    def test_only_localized_resources_are_filtered(self):
        script = Path(bundle.__file__).with_name('pack-locales.py')
        for mac in (False, True):
            with self.subTest(mac=mac), tempfile.TemporaryDirectory() as directory:
                root = Path(directory) / 'resources'
                root.mkdir()
                keep = ['en', 'en_GB', 'ja', 'ko'] if mac else ['en-US', 'en-GB', 'ja', 'ko']
                keep += [tag + '_NEUTER' for tag in keep]
                def resource(tag):
                    return root / (f'{tag}.lproj/locale.pak' if mac else f'{tag}.pak')
                for tag in [*keep, 'fr', 'fr_NEUTER']:
                    path = resource(tag)
                    path.parent.mkdir(exist_ok=True)
                    path.write_bytes(b'fixture')
                (root / 'icudtl.dat').write_bytes(b'icu')
                subprocess.run([sys.executable, script, root, *(['--mac'] if mac else [])],
                               cwd=directory, check=True)
                self.assertEqual((root / 'icudtl.dat').read_bytes(), b'icu')
                self.assertFalse(resource('fr').exists())
                self.assertFalse(resource('fr_NEUTER').exists())
                for tag in keep:
                    self.assertEqual(resource(tag).read_bytes(), b'fixture')

    def test_cache_hits_must_match_lock(self):
        payload = b'local fixture'
        pin = dict(size=len(payload), target='test', sha1=hashlib.sha1(payload, usedforsecurity=False).hexdigest(),
                   sha256=hashlib.sha256(payload).hexdigest())
        with tempfile.TemporaryDirectory() as directory:
            cache = Path(directory)
            file = cache / 'cef_binary_1_test_minimal.tar.xz'
            file.write_bytes(payload)
            self.assertEqual(sdk.acquire(cache, '1', pin), file)
            file.write_bytes(payload[::-1])
            with self.assertRaises(ValueError):
                sdk.acquire(cache, '1', pin)
