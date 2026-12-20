import base64
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

from sign_updates import sign
from verify_published import verify


class UpdateSigningTest(unittest.TestCase):
    def test_optional_signing_and_published_checksums(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            manifest = root / 'release.json'
            digest = hashlib.sha256(b'test').hexdigest()
            hashes = {'unum-1.2.3-linux-amd64.AppImage': digest, 'envd.tar.gz': digest}
            data = dict(version='1.2.3', commit='abc', sha256=hashes)
            manifest.write_text(json.dumps(data))
            sign(root, '', '')
            self.assertEqual(json.loads(manifest.read_text()), data)
            seed = base64.b64encode(bytes(range(32))).decode()
            public = 'A6EHv/POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg='
            for args in [('', seed), (public, ''), ('bad', seed)]:
                with self.assertRaises(ValueError):
                    sign(root, *args)
            sign(root, public, seed)
            signed = json.loads(manifest.read_text())
            # Same interoperable fixture used by the Dart client test.
            self.assertEqual(signed.pop('update_signature'),
                             'lnE+v4E9PWizd600OuElGe5UnY39EQ/Nf1mirz8VkmZYsmj5ERKUuIl+n37qyOFmqEM5UwRbfCjKMR3pvyBoAw==')
            self.assertEqual(signed, data)
            assets = {**hashes, **{p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in root.iterdir()}}
            verify(root, 'v1.2.3', 'abc', [dict(name=n, digest='sha256:' + h) for n, h in assets.items()])


if __name__ == '__main__':
    unittest.main()
