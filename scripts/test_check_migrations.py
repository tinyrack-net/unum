"""Forward-only policy tests; no database, commits or remote Git operations."""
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

    def test_requires_existing_baseline_in_every_history(self):
        for directory in policy.DIRECTORIES:
            old = history()
            del old[f'{directory}/{policy.BASELINE}']
            with self.subTest(directory=directory), self.assertRaisesRegex(ValueError, 'Missing'):
                policy.check(old, history())
        with patch.object(policy, 'git', side_effect=[b'a' * 40, b'']):
            with self.assertRaisesRegex(ValueError, 'No migration history'):
                policy.previous('empty')
        with patch.object(policy, 'git', side_effect=subprocess.CalledProcessError(128, 'git')):
            with self.assertRaises(subprocess.CalledProcessError):
                policy.previous('missing')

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
        policy.check(policy.previous('HEAD'), policy.candidate())
        workflow = (policy.ROOT / '.github/workflows/ci.yml').read_text(encoding='utf-8')
        job = workflow.split('\n  version:\n')[1].split('\n  rust:\n')[0]
        for fragment in ('fetch-depth: 0', 'github.event.pull_request.base.sha', 'github.event.before',
                         "workflow_dispatch) base='HEAD^1'", 'python3 scripts/check_migrations.py --base "$base"'):
            self.assertIn(fragment, job)

    def test_rust_job_keeps_private_postgres_and_upgrade_checks(self):
        workflow = (policy.ROOT / '.github/workflows/ci.yml').read_text(encoding='utf-8')
        job = workflow.split('\n  rust:\n')[1].split('\n  flutter:\n')[0]
        self.assertNotIn('continue-on-error:', job)
        self.assertNotIn('\n        if:', job)
        self.assertNotIn('secrets.', job)
        lines = [line.strip() for line in job.splitlines() if not line.lstrip().startswith('#')]
        for fragment in ('actions/checkout@', 'persist-credentials: false',
                         'rustup default stable', 'psycopg[binary]==3.3.11', 'websockets>=15',
                         'BASH_REMATCH[1] >= 7', 'postgresql-18 postgresql-client-18 libpq5',
                         'liburing2', 'echo "$bin" >> "$GITHUB_PATH"'):
            self.assertIn(fragment, '\n'.join(lines))
        for fragment in ('cargo test --locked --workspace', 'scripts/test_verify_external.py PostgresTests',
                         'tools/pg-capsule-fixture/server.py', 'run: scripts/test-migrations'):
            self.assertIn(fragment, job)
