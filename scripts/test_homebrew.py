import hashlib
import json
from pathlib import Path
import tempfile
import unittest

from release.homebrew import current, generate


AMD = 'unum-1.2.3-linux-amd64.AppImage'
ARM = 'unum-1.2.3-linux-arm64.AppImage'
DMG = 'unum-1.2.3-darwin-arm64.dmg'


def snapshot(*names):
    hashes = {name: hashlib.sha256(name.encode()).hexdigest() for name in ('server.tar.gz', *names)}
    raw = json.dumps(dict(version='1.2.3', sha256=hashes)).encode()
    hashes['release.json'] = hashlib.sha256(raw).hexdigest()
    assets = [dict(name=n, state='uploaded', digest='sha256:' + d) for n, d in hashes.items()]
    return dict(id=42, tag_name='v1.2.3', draft=False, prerelease=False, assets=assets), raw


class HomebrewTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.tap = Path(temp.name)
        self.formula = self.tap / 'Formula/unum.rb'
        self.cask = self.tap / 'Casks/unum.rb'

    def test_server_or_single_appimage_leaves_tap_alone(self):
        for names in ((), (AMD,), (ARM,)):
            generate(*snapshot(*names), self.tap)
            self.assertEqual(list(self.tap.iterdir()), [])

    def test_independent_entries(self):
        generate(*snapshot(DMG, AMD), self.tap)
        self.assertFalse(self.formula.exists())
        cask = self.cask.read_text(encoding='utf-8')
        self.assertIn(DMG, cask)
        self.assertIn(hashlib.sha256(DMG.encode()).hexdigest(), cask)
        generate(*snapshot(ARM, AMD), self.tap)
        self.assertEqual(self.cask.read_text(encoding='utf-8'), cask)
        formula = self.formula.read_text(encoding='utf-8')
        for name in (ARM, AMD):
            self.assertIn(name, formula)
            self.assertIn(hashlib.sha256(name.encode()).hexdigest(), formula)

    def test_rejects_tampering_before_writing(self):
        release, raw = snapshot(AMD, ARM, DMG)
        with self.assertRaises(ValueError):
            generate(release, raw + b' ', self.tap)
        for asset in release['assets']:
            digest = asset['digest']
            asset['digest'] = 'sha256:' + 'f' * 64
            with self.assertRaises(ValueError):
                generate(release, raw, self.tap)
            asset['digest'] = digest
        self.assertEqual(list(self.tap.iterdir()), [])

    def test_unindexed_upload_is_not_trusted(self):
        release, raw = snapshot(AMD, DMG)
        release['assets'].append(dict(name=ARM, state='uploaded', digest='sha256:' + 'a' * 64))
        generate(release, raw, self.tap)
        self.assertFalse(self.formula.exists())
        self.assertTrue(self.cask.exists())

    def test_rejects_wrong_release(self):
        release, raw = snapshot(DMG)
        for change in (dict(tag_name='v1.2.4'), dict(prerelease=True), dict(draft=True)):
            with self.assertRaises(ValueError):
                generate(release | change, raw, self.tap)

    def test_recheck_before_push(self):
        release, _ = snapshot(DMG)
        self.assertTrue(current(release, release))
        self.assertFalse(current(release, release | dict(id=43)))
        self.assertFalse(current(release, release | dict(tag_name='v1.2.4')))
        changed, _ = snapshot(DMG)
        changed['assets'][1]['state'] = 'starter'
        self.assertFalse(current(release, changed))


if __name__ == '__main__':
    unittest.main()
