"""Stage only Unum's CEF translations in the builder's private extraction tree."""
import argparse
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('directory', type=Path)
parser.add_argument('--mac', action='store_true')
args = parser.parse_args()
# All three builders run in a fresh SDK build directory. Never touch the
# archive or an installed application. Keep gender variants of the same locale.
locales = ('en', 'en_GB', 'ja', 'ko') if args.mac else ('en-US', 'en-GB', 'ja', 'ko')
suffix = '.lproj' if args.mac else '.pak'
unused = Path('unused-locales')
unused.mkdir()
for entry in args.directory.glob('*' + suffix):
    if not any(entry.stem == tag or entry.stem.startswith(tag + '_') for tag in locales):
        entry.rename(unused / entry.name)
