"""Forward-only policy tests; no database, commits or remote Git operations."""
import json
import subprocess
import unittest
from unittest.mock import patch

import check_migrations as policy


def history():
    return {f'{directory}/{policy.BASELINE}': b'CREATE TABLE t (id int);\n'
            for directory in policy.DIRECTORIES}


class ForwardOnly(unittest.TestCase):
    def test_each_schema_preserves_baseline_and_later_bytes_and_names(self):
        for directory in policy.DIRECTORIES:
            old = history() | {f'{directory}/0010_later.sql': b'SELECT 1;\n'}
            for name in (policy.BASELINE, '0010_later.sql'):
                path = f'{directory}/{name}'
                with self.subTest(path=path):
                    for replacement in (b'', old[path].replace(b'\n', b'\r\n')):
                        with self.assertRaises(ValueError):
                            policy.check(old, old | {path: replacement})
                    removed = old.copy()
                    del removed[path]
                    with self.assertRaises(ValueError):
                        policy.check(old, removed)
                    with self.assertRaises(ValueError):
                        policy.check(old, removed | {path.replace(name, '0011_renamed.sql'): old[path]})

    def test_numeric_order_per_schema_not_lexical_or_global(self):
        old = history() | {'crates/core/migrations/0010_later.sql': b'one'}
        policy.check(old, old)
        policy.check(old, old | {'crates/core/migrations/11_next.sql': b'two',
                                 'crates/vault/migrations/0002_next.sql': b'three'})
        for name in ('9_insert.sql', '00001_alias.sql', '10_duplicate.sql', '0_zero.sql',
                     '9223372036854775808_overflow.sql', 'oops.sql', '11_rollback.down.sql',
                     'postgres/0011_nested.sql'):
            with self.subTest(name=name), self.assertRaises(ValueError):
                policy.check(old, old | {f'crates/core/migrations/{name}': b'bad'})
        with self.assertRaises(ValueError):
            policy.check(old, old | {'crates/core/migrations/11_next.sql': b'a',
                                     'crates/core/migrations/0011_alias.sql': b'b'})

    def test_only_pinned_commit_allows_transition_and_still_requires_baselines(self):
        with patch.object(policy, 'git', return_value=policy.PRE_BASELINE.encode()) as git:
            old = policy.previous('HEAD')
            git.assert_called_once_with('rev-parse', '--verify', '--end-of-options', 'HEAD^{commit}')
        policy.check(old, policy.candidate())
        with self.assertRaises(ValueError):
            policy.check(old, {})
        with self.assertRaises(ValueError):
            policy.check({'crates/core/migrations/postgres/0001_init.sql': b'legacy'}, history())
        with patch.object(policy, 'git', side_effect=[b'd5bf381' + b'0' * 33, b'']):
            with self.assertRaisesRegex(ValueError, 'No migration history'):
                policy.previous('d5bf381')
        with patch.object(policy, 'git', side_effect=subprocess.CalledProcessError(128, 'git')):
            with self.assertRaises(subprocess.CalledProcessError):
                policy.previous('missing')

    def test_version_bump_still_requires_exact_original_history(self):
        with patch.object(policy, 'git', side_effect=[policy.VERSION_BUMP.encode(), b'']) as git:
            self.assertIsNone(policy.previous('main'))
            self.assertEqual(git.call_args.args, ('diff', '--exit-code', '--quiet', policy.PRE_BASELINE,
                                                  policy.VERSION_BUMP, '--', *policy.DIRECTORIES, 'crates/core/compat'))
        with patch.object(policy, 'git', side_effect=[policy.VERSION_BUMP.encode(), subprocess.CalledProcessError(1, 'git')]):
            with self.assertRaises(subprocess.CalledProcessError):
                policy.previous('main')

    def test_transition_matches_all_three_exact_sqlx_checksums(self):
        files = policy.candidate()
        contract = json.loads((policy.ROOT / 'tools/rebaseline/contract.json').read_bytes())
        for directory in policy.DIRECTORIES:
            path = f'{directory}/{policy.BASELINE}'
            for bad in (files[path] + b' ', files[path].replace(b'\n', b'\r\n')):
                with self.subTest(path=path), self.assertRaisesRegex(ValueError, 'contract.json'):
                    policy.check(None, files | {path: bad})
        for bad in ({'revision': 'other'}, {'target': {}}, {'target': contract['target'] | {'extra': []}}):
            with self.assertRaisesRegex(ValueError, 'contract.json'):
                policy.check_transition(files, contract | bad)

    def test_batch_preserves_exact_blob_boundaries(self):
        entries = batch = b''
        files = history()
        for i, path in enumerate(files):
            oid = f'{i:040x}'.encode()
            files[path] += b'\n' * i + b'-- no trailing newline'
            entries += b'100644 blob ' + oid + b'\t' + path.encode() + b'\0'
            batch += oid + b' blob %d\n' % len(files[path]) + files[path] + b'\n'
        with patch.object(policy, 'git', side_effect=[b'f' * 40, entries, batch]):
            self.assertEqual(policy.previous('main'), files)

    def test_working_tree_and_ci_gate(self):
        policy.check(None, policy.candidate())
        workflow = (policy.ROOT / '.github/workflows/ci.yml').read_text(encoding='utf-8')
        job = workflow.split('\n  version:\n')[1].split('\n  rust:\n')[0]
        for fragment in ('fetch-depth: 0', 'github.event.pull_request.base.sha', 'github.event.before',
                         "workflow_dispatch) base='HEAD^1'", 'python3 scripts/check_migrations.py --base "$base"'):
            self.assertIn(fragment, job)

    def test_rust_job_rehearses_both_histories_before_publication(self):
        workflow = (policy.ROOT / '.github/workflows/ci.yml').read_text(encoding='utf-8')
        job = workflow.split('\n  rust:\n')[1].split('\n  flutter:\n')[0]
        self.assertNotIn('continue-on-error:', job)
        self.assertNotIn('\n        if:', job)
        self.assertNotIn('secrets.', job)
        lines = [line.strip() for line in job.splitlines() if not line.lstrip().startswith('#')]
        for fragment in ('actions/checkout@', 'persist-credentials: false', 'fetch-depth: 0',
                         'rustup default stable', 'psycopg[binary]==3.3.11', 'websockets>=15',
                         'BASH_REMATCH[1] >= 7', 'pg_trgm.control', 'pg_trgm.so', 'postgresql-18 postgresql-client-18 libpq5',
                         'liburing2', 'export LD_LIBRARY_PATH="$UNUM_TEST_PG_ROOT/lib/x86_64-linux-gnu"',
                         'echo "$bin" >> "$GITHUB_PATH"',
                         'PRE_BASELINE: ' + policy.PRE_BASELINE):
            self.assertIn(fragment, '\n'.join(lines))
        steps = [
            'cargo build --locked -p unum-core --bin unum-server',
            'new="$GITHUB_WORKSPACE/target/debug/unum-server"',
            'python3 -B tools/rebaseline/run.py test',
            'python3 -B tools/rebaseline/test_preflight.py "$new"',
            'git --no-replace-objects archive "$PRE_BASELINE" | tar -x -C "$old"',
            '(cd "$old" && cargo build --locked -p unum-core --bin unum-server --target-dir "$old/target")',
            'python3 -B tools/rebaseline/binaries.py "$old/target/debug/unum-server" "$new"',
            'python3 -B tools/rebaseline/test_s3_http.py "$old/target/debug/unum-server" "$new"',
        ]
        positions = [lines.index(step) for step in steps]
        self.assertEqual(positions, sorted(positions))
