import base64
import json
import os
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import patch

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

import attach
from sign_updates import sign


class PlatformAttach(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(temp.name)
        self.version = '1.2.3'
        self.tag = 'v' + self.version
        self.sha = 'a' * 40
        self.root = Path('published')
        self.root.mkdir()
        self.seed = base64.b64encode(bytes(range(32))).decode()
        key = Ed25519PrivateKey.from_private_bytes(base64.b64decode(self.seed))
        self.public = base64.b64encode(key.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)).decode()
        hashes = {}
        for kind in ('compose', 'kubernetes'):
            name = f'unum-{self.version}-{kind}.tar.gz'
            (self.root / name).write_bytes(b'server')
            hashes[name] = attach.digest(self.root / name)
        (self.root / 'release.json').write_text(json.dumps(dict(version=self.version, commit=self.sha,
                                                                sha256=hashes, images={'server':'unchanged'})))
        sign(self.root, self.public, self.seed)

    def snapshot(self, tag, commit):
        self.assertEqual((tag, commit), (self.tag, self.sha))
        return dict(id=42, assets=[dict(name=p.name, digest='sha256:' + attach.digest(p))
                                  for p in sorted(self.root.iterdir())])

    def gh(self, cmd, verb, tag, *args):
        self.assertEqual((cmd, tag), ('release', self.tag))
        if verb == 'download':
            Path('previous').mkdir()
            for name in attach.INDEX:
                shutil.copy(self.root / name, 'previous')
            return
        self.assertEqual(verb, 'upload')
        for arg in args:
            if arg == '--clobber':
                continue
            name = Path(arg).name
            self.assertEqual('--clobber' in args, name in attach.INDEX)
            if name not in attach.INDEX:
                self.assertFalse((self.root / name).exists())
            shutil.copy(arg, self.root / name)

    def run_platform(self, platform):
        for name in ('incoming', 'previous', 'assets'):
            if Path(name).exists():
                shutil.rmtree(name)
        for name, folder in attach.expected(self.version, platform).items():
            path = Path('incoming') / folder / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(name)
        with patch.dict(os.environ, GITHUB_REF_NAME=self.tag, GITHUB_SHA=self.sha,
                        PLATFORM=platform, UNUM_UPDATE_PUBLIC_KEY=self.public), \
             patch.object(attach, 'snapshot', self.snapshot), patch.object(attach, 'gh', self.gh):
            attach.main('prepare')
            sign(Path('assets'), self.public, self.seed)
            attach.main('publish')

    def test_out_of_order_and_retry(self):
        for platform in ('android', 'linux-arm64', 'ios', 'windows-amd64', 'linux-amd64',
                         'windows-arm64', 'darwin-arm64', 'android'):
            self.run_platform(platform)
            m = json.loads((self.root / 'release.json').read_bytes())
            self.assertEqual(m['images'], {'server':'unchanged'})
            attach.signature(m, self.public)
        self.assertEqual(len(m['sha256']), 18)

    def test_mismatched_binary_is_never_replaced(self):
        name = next(iter(attach.expected(self.version, 'ios')))
        (self.root / name).write_text('different bytes')
        with self.assertRaisesRegex(ValueError, 'Refusing to replace'):
            self.run_platform('ios')
        self.assertEqual((self.root / name).read_text(), 'different bytes')

    def test_resume_only_matching_unindexed_asset(self):
        name = next(iter(attach.expected(self.version, 'ios')))
        (self.root / name).write_text(name)
        self.run_platform('ios')
        self.assertIn(name, json.loads((self.root / 'release.json').read_bytes())['sha256'])

    def test_reject_wrong_identity_and_unknown_files(self):
        with self.assertRaises(ValueError):
            attach.merge(self.root, 'v1.2.4', self.sha, self.snapshot(self.tag, self.sha)['assets'], {}, self.public)
        (self.root / 'foreign').write_text('unknown')
        with self.assertRaises(ValueError):
            self.run_platform('android')


if __name__ == '__main__':
    unittest.main()
