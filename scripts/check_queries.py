"""Keep signed-in screens behind the session's shared read boundary."""
import pathlib
import re
import sys

root = pathlib.Path(__file__).resolve().parents[1] / 'app/lib/src'
queries = (root / 'queries.dart').read_text(encoding='utf-8')
reads = set(re.findall(r'Query\(\(a\) => a\.(\w+)\(\)', queries))
assert 'providers' in reads and 'fileTimeline' in reads, 'query declaration format changed'
reads.add('providerModels')
pattern = re.compile(r'\bCoreApi\s*\(|\.\s*(?:' + '|'.join(sorted(reads)) + r')\s*\(')
errors = []
for folder in ('pages', 'chat'):
    for path in (root / folder).rglob('*.dart'):
        if path.name in {'login_page.dart', 'setup_page.dart'}:
            continue  # Before a signed-in session exists.
        source = path.read_text(encoding='utf-8')
        for match in pattern.finditer(source):
            line = source.count('\n', 0, match.start()) + 1
            errors.append(f'{path.relative_to(root)}:{line}: use session.queries for {match[0]}')
if errors:
    sys.exit('\n'.join(errors))
