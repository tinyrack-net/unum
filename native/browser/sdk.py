"""Build-time only: acquire or verify a pinned CEF Minimal binary archive."""

import argparse
import hashlib
import json
from pathlib import Path
import tempfile
from urllib.parse import quote
from urllib.request import urlopen


CDN = 'https://cef-builds.spotifycdn.com/'
CHUNK = 1024 * 1024


def verify(path, pin):
    if not path.is_file() or path.stat().st_size != pin['size']:
        raise ValueError(f'Missing archive or wrong size: {path}')
    # SHA-1 matches the upstream index; SHA-256 is independently pinned here.
    sha1 = hashlib.sha1(usedforsecurity=False)
    sha256 = hashlib.sha256()
    with path.open('rb') as archive:
        while chunk := archive.read(CHUNK):
            sha1.update(chunk)
            sha256.update(chunk)
    if sha256.hexdigest() != pin['sha256'] or sha1.hexdigest() != pin['sha1']:
        raise ValueError(f'CEF archive checksum mismatch: {path}')
    return path


def acquire(cache, version, pin):
    name = f"cef_binary_{version}_{pin['target']}_minimal.tar.xz"
    path = cache / name
    if path.exists():
        return verify(path, pin)

    cache.mkdir(parents=True, exist_ok=True)
    # Keep partial downloads private and publish atomically on the same volume.
    with tempfile.TemporaryDirectory(dir=cache) as work:
        partial = Path(work) / 'download'
        with urlopen(CDN + quote(name), timeout=120) as response, partial.open('wb') as out:
            while chunk := response.read(CHUNK):
                if out.tell() + len(chunk) > pin['size']:
                    raise ValueError('CEF download exceeds pinned size')
                out.write(chunk)
        verify(partial, pin)
        partial.replace(path)
    return path


def main():
    lock = json.loads(Path(__file__).with_name('cef.lock.json').read_text(encoding='utf-8'))
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('platform', choices=lock['platforms'])
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument('cache_dir', nargs='?', type=Path)
    source.add_argument('--verify', metavar='PATH', type=Path)
    args = parser.parse_args()
    pin = lock['platforms'][args.platform]
    try:
        if args.verify is not None:
            path = verify(args.verify.resolve(), pin)
        else:
            path = acquire(args.cache_dir.resolve(), lock['version'], pin)
    except (OSError, ValueError) as exc:
        parser.exit(1, f'{exc}\n')
    print(path)


if __name__ == '__main__':
    main()
