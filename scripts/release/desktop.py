"""Verify that a desktop bundle contains the tested envd executable."""
import argparse
import filecmp
import os
from pathlib import Path

if __package__:
    from . import envd
else:
    import envd


def verify(platform, bundle):
    binaries = bundle / 'MacOS' if platform.startswith('darwin-') else bundle
    packaged = binaries / envd.executable(platform)
    if not os.access(packaged, os.X_OK) or not filecmp.cmp(os.environ['UNUM_ENVD'], packaged, shallow=False):
        raise ValueError(f'Invalid packaged executable: {packaged}')
    print(f'Verified {platform}: envd')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['verify'])
    parser.add_argument('platform', choices=envd.TARGETS)
    parser.add_argument('bundle', type=Path)
    args = parser.parse_args()
    verify(args.platform, args.bundle)
