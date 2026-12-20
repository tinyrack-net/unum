"""Sign the validated release's update index without adding a GitHub asset."""
import base64
import hashlib
import json
import os
from pathlib import Path
import re


def sign(directory, public_key, seed):
    if not public_key and not seed:
        print('::notice::No update keys configured; manual updates only')
        return
    # Ubuntu's system python3-cryptography; unsigned builds need no extra packages.
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
    from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

    key = Ed25519PrivateKey.from_private_bytes(base64.b64decode(seed, validate=True))
    raw = key.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
    if base64.b64encode(raw).decode() != public_key:
        raise ValueError('Update key pair missing or mismatched')

    path = directory / 'release.json'
    manifest = json.loads(path.read_bytes())
    hashes = manifest['sha256']
    version = manifest['version']
    if not hashes or not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+(?:-[a-zA-Z0-9.-]+)?', version):
        raise ValueError('Invalid release')
    lines = ['unum-updates-v1', version]
    for name, digest in sorted(hashes.items()):
        if not re.fullmatch(r'[a-zA-Z0-9_.-]+', name) or not re.fullmatch(r'[a-f0-9]{64}', digest):
            raise ValueError('Invalid asset metadata')
        lines.append(f'{digest}  {name}')
    signature = key.sign(('\n'.join(lines) + '\n').encode('ascii'))
    manifest['update_signature'] = base64.b64encode(signature).decode()
    path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + '\n')
    sums = {**hashes, path.name: hashlib.sha256(path.read_bytes()).hexdigest()}
    (directory / 'SHA256SUMS').write_text(''.join(f'{d}  {n}\n' for n, d in sums.items()))


if __name__ == '__main__':
    sign(Path('assets'), os.environ['UNUM_UPDATE_PUBLIC_KEY'], os.environ['UNUM_UPDATE_SIGNING_SEED'])
