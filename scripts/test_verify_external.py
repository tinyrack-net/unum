"""Exercise the external scenario with no Docker, sockets or third-party modules."""

from contextlib import ExitStack, closing, redirect_stdout, redirect_stderr
import io
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import MagicMock, Mock, patch

import external_check as ext


class ExternalTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory(prefix='external tests '))).resolve()
        self.empty = self.root / 'empty.env'
        self.empty.touch()
        run = '0123456789ab-0123456789abcdef'
        self.source = dict(STACK='unum-' + run + '-1', NET='10.241.254', UNUM_IMAGE_TAG='verify-' + run,
                           UNUM_COMPOSE_EMPTY=str(self.empty), KEEP='1', AWS_SESSION_TOKEN='private',
                           LLM_API_KEY='private', COMPOSE_PROJECT_NAME='private', ENV_FILE='private',
                           VAULT_KEY_PATH='private', DATABASE_URL='private', BIFROST_DEV_API_KEY='private',
                           BROWSER_BACKEND='private', BROWSER_CDP_URL='private',
                           UNRELATED_TOKEN='private', SYSTEMROOT='system', DOCKER_CONTEXT='test')
        self.env = ext.environment(self.source)
        self.processes = []
        self.popen = self.enterContext(patch.object(subprocess, 'Popen', side_effect=self.spawn))
        self.commands = []
        self.run_cmd = self.enterContext(patch.object(subprocess, 'run', side_effect=self.command))
        self.http = MagicMock(TransportError=ConnectionError)
        self.client = self.http.Client.return_value.__enter__.return_value
        self.client.get.return_value.is_success = True
        self.client.request.side_effect = self.request
        self.enterContext(patch.dict(sys.modules, httpx=self.http))
        self.err = self.enterContext(redirect_stderr(io.StringIO()))
        self.out = self.enterContext(redirect_stdout(io.StringIO()))
        self.restored = False
        self.owners = 0
        self.admin = 'a' * 64
        self.member = 'b' * 64
        self.reports = [dict(title='RecoveryKeep', status='completed'), dict(title='RecoveryFail', status='failed')]
        self.exit_code = b'137\r\n'
        self.connections = b'5'
        self.state = b'1|1|RecoveryKeep'
        self.mounts = [{'Type': 'bind', 'RW': False}]

    def connect_db(self, restored):
        # Run the Connect SQL against the actual SQLite migration, not canned counts.
        folder = self.root / ('fresh' if restored else 'original')
        folder.mkdir(exist_ok=True)
        db = sqlite3.connect(folder / 'fixture.db', isolation_level=None)
        self.addCleanup(db.close)
        db.execute('PRAGMA foreign_keys=ON')
        db.create_function('decode', 2, lambda value, fmt: bytes.fromhex(value) if fmt == 'hex' else None)
        if not restored:
            migrations = ext.ROOT / 'crates/core/migrations/sqlite'
            accounts = (migrations / '0039_accounts.sql').read_text(encoding='utf-8')
            start = accounts.index('CREATE TABLE sessions (')
            db.execute('CREATE TABLE accounts(id TEXT PRIMARY KEY, status TEXT)')
            db.execute(accounts[start:accounts.index(';', start)])
            db.execute("INSERT INTO accounts VALUES ('owner','active')")
            db.execute("INSERT INTO sessions VALUES ('parent','owner','member','invalid',1,1,NULL)")
            for name in ('0054_connect.sql', '0055_connect_delivery.sql', '0056_connect_remote.sql',
                         '0057_connect_identity.sql', '0058_connect_registration.sql',
                         '0059_connect_settings.sql', '0060_connect_platform.sql',
                         '0061_connect_push_control.sql', '0062_push_subscriptions.sql', '0063_push_only.sql',
                         '0064_connect_capabilities.sql', '0065_connect_origin.sql'):
                db.executescript((migrations / name).read_text(encoding='utf-8'))
            db.executescript((ext.ROOT / 'crates/vault/migrations/sqlite/0007_connect_keys.sql').read_text())
        return db

    def spawn(self, argv, **kwargs):
        process = Mock()
        process.poll.return_value = None
        self.processes.append(process)
        kwargs['stdout'].write(f'{5000 + len(self.processes)}\r\n'.encode())
        return process

    def command(self, argv, *, env, input, **kwargs):
        self.assertTrue(kwargs['check'])
        self.assertNotIn('private', env.values())
        self.assertEqual(env['SYSTEMROOT'], 'system')
        self.assertEqual(env['DOCKER_CONTEXT'], 'test')
        self.assertNotIn(self.admin, str(argv))
        self.assertNotIn(self.admin, env.values())
        self.assertTrue(Path(env['VAULT_KEY_PATH']).is_file())
        if argv[:2] == ('docker', 'compose'):
            self.assertEqual(argv[2:6], ('-p', env['STACK'], '--env-file', str(self.empty)))
            self.assertEqual(env['ENV_FILE'], str(self.empty))
            profile = argv.index('--profile')
            overlay = Path(env['VAULT_KEY_PATH']).parent / 'test.yaml'
            self.assertEqual(argv[6:profile], (
                '-f', 'deploy/compose.yaml', '-f', 'deploy/compose.test.yaml',
                '-f', 'deploy/compose.external.yaml', '-f', str(overlay),
                '-f', 'deploy/compose.browser-disabled.yaml'))
            self.assertIn('  core:\n    depends_on: !reset []\n', overlay.read_text(encoding='utf-8'))
            self.assertEqual(argv[profile + 1], 'postgres')
            argv = argv[profile + 2:]
        self.commands.append((argv, input))
        output = b''
        if argv[0] == 'port':
            self.restored = env['DATABASE_URL'].endswith('/restored_unum')
            output = b'127.0.0.1:8124' if self.restored else b'127.0.0.1:8123'
        elif argv[0] == 'ps':
            output = b'new' if self.restored else b'old'
        elif argv[:2] == ('docker', 'inspect'):
            output = json.dumps([dict(HostConfig=dict(ReadonlyRootfs=True), State=dict(Running=True),
                                      RestartCount=0, Mounts=self.mounts)]).encode()
        elif argv[:2] == ('docker', 'wait'):
            output = self.exit_code
        elif 'pg_dump' in argv:
            if argv[-1] == 'unum':
                fresh = self.connect_db(True)
                self.db.backup(fresh)
                self.db.close()
                fresh.close()
                self.db = self.connect_db(True)
            output = b'\xff\r\n' + argv[-1].encode()
        elif 'psql' in argv:
            self.assertIn('ON_ERROR_STOP=1', argv)
            if input is not None:
                self.assertEqual(input, b'\xff\r\n' + argv[-1].removeprefix('restored_').encode())
            else:
                sql = argv[-1]
                if sql.startswith(('INSERT INTO sessions', 'UPDATE connect_identity')) and not hasattr(self, 'db'):
                    self.db = self.connect_db(False)
                if sql.startswith('INSERT INTO sessions') or 'connect_' in sql or 'push_targets' in sql or 'push_subscriptions' in sql:
                    target = 'vault' if 'vault_connect_keys' in sql else 'unum'
                    self.assertEqual(argv[argv.index('-d') + 1], ('restored_' if self.restored else '') + target)
                    row = self.db.execute(sql).fetchone()
                    if row:
                        output = '|'.join(map(str, row)).encode()
                elif sql.startswith('SELECT c.owner_id, c.id FROM conversations'):
                    name = 'member' if self.owners == 10 else f'growth{self.owners - 1}'
                    self.assertIn(f"a.email='{name}@example.test' AND c.is_main=1", sql)
                    output = f'{self.owners}|main-{self.owners}'.encode()
                elif 'pg_namespace' in sql:
                    output = b'public'
                elif 'pg_stat_activity' in sql:
                    output = self.connections
                elif 'count(*) FROM accounts' in sql:
                    output = b'11'
                elif 'running=2' in sql:
                    output = self.state
                elif 'subagent_report' in sql:
                    output = ('Reports: ' + json.dumps(self.reports)).encode()
                elif sql.startswith('SELECT output_limit'):
                    output = b'53123'
                elif 'EXCEPT' in sql:
                    output = b'copy'
                elif 'SELECT running' in sql:
                    output = b'0|Server restarted'
        return subprocess.CompletedProcess(argv, 0, output)

    def request(self, method, url, headers, **kwargs):
        base, path = url.split('/api/')
        self.assertEqual(base, 'http://127.0.0.1:8124' if self.restored else 'http://127.0.0.1:8123')
        body = kwargs.get('json', {})
        response = Mock(status_code=200)
        member = headers.get('Authorization') == 'Bearer ' + self.member
        if path in ('llm/connections/check', 'setup', 'auth/login'):
            self.assertFalse(headers)
        else:
            self.assertEqual(headers, {'Authorization': 'Bearer ' + (self.member if member else self.admin)})
        if path == 'llm/connections/check':
            self.assertEqual(body['connection']['base_url'], 'http://host.docker.internal:5002/v1')
            data = dict(draft_id='draft', models=[], listing='ok')
        elif path == 'setup':
            self.assertEqual(body['connection'], dict(draft_id='draft', default_model='test'))
            data = dict(token=self.admin)
        elif path == 'admin/users':
            self.assertFalse(member)
            self.owners += 1
            data = dict(id=self.owners)
        elif path == 'auth/login':
            data = dict(token=self.member)
        elif path == 'me':
            data = dict(id=self.owners)
        elif path == 'conversations':
            self.assertTrue(member)
            data = [dict(id=f'main-{self.owners}', is_main=True, title='Unum', project=None)]
        elif path in ('envs', 'envs/temporary', 'vault/secrets'):
            data = [dict(name='member' if member else 'desktop')] if self.restored else []
        elif path == 'connect/devices':
            data = [dict(id=r[0]) for r in self.db.execute('SELECT session_id FROM connect_devices')] if member else []
        elif path.startswith('connect/devices/'):
            self.assertTrue(member)
            self.assertEqual(method, 'DELETE')
            ident = path.split('/')[-1]
            self.assertEqual(ident, ext.KEEP_DEVICE if self.restored else ext.DROP_DEVICE)
            self.assertEqual(self.db.execute('DELETE FROM sessions WHERE id=?', (ident,)).rowcount, 1)
            response.status_code = 204
            data = None
        elif path == 'settings/providers':
            data = dict(providers=[])
        elif path == 'attachments?name=probe.txt':
            data = dict(id='obj' if member else 'probe')
        elif path.startswith('attachments/'):
            if member != (path == 'attachments/obj'):
                response.status_code = 404
            response.content = b'member' if member else b'round-trip'
            data = None
        elif path.endswith('/run'):
            data = dict(html='<p>Restored</p>' if 'site' in path else '13')
        elif path.endswith('/manage'):
            data = dict(revision=3, generation=1) if body['op'] == 'restore' else dict(id='copy', generation=0)
        elif path.endswith('/library'):
            data = [] if member else [dict(id=name, has_view=True, tools=[]) for name in ('counter', 'site')]
        elif path.endswith('/history'):
            data = [dict(revision=i) for i in (3, 2, 1)]
        elif path.endswith('/source?revision=2'):
            if member:
                response.status_code = 409
            data = dict(id='counter', revision=2, title='Counter', code='export default async ()=>0')
        else:
            self.fail(path)
        response.json.return_value = data
        return response

    def cleaned(self):
        self.assertFalse(Path(self.env['VAULT_KEY_PATH']).parent.exists())
        for process in self.processes:
            process.terminate.assert_called_once()
            process.wait.assert_called()
        self.assertEqual(self.commands[-1][0], ('down', '-t', '1', '-v'))

    def test_connect_detects_damaged_delivery_or_missing_cleanup(self):
        db = self.connect_db(False)
        for sql in ext.connect_seed():
            db.execute(sql)

        def query(sql):
            return '|'.join(map(str, db.execute(sql).fetchone()))

        db.execute('DELETE FROM sessions WHERE id=?', (ext.DROP_DEVICE,))
        ext.connect_state(query, True)
        for sql, error in [
            ('DELETE FROM connect_identity', 'identity'),
            ('UPDATE connect_identity SET sealed=zeroblob(64)', 'identity'),
            ('UPDATE connect_deliveries SET sealed=zeroblob(61)', 'mapping'),
            ('UPDATE connect_devices SET push=0', 'mapping'),
            ('UPDATE connect_devices SET remote=0', 'mapping'),
            ("UPDATE accounts SET status='disabled'", 'mapping'),
            ('DELETE FROM connect_delivery_targets WHERE device_id NOT IN (SELECT device_id FROM connect_deliveries)', 'cleanup'),
            ('DELETE FROM connect_remote_targets WHERE device_id NOT IN (SELECT device_id FROM connect_remotes)', 'cleanup'),
        ]:
            with self.subTest(sql=sql):
                db.execute('SAVEPOINT fixture')
                db.execute(sql)
                with self.assertRaisesRegex(RuntimeError, error):
                    ext.connect_state(query, True)
                db.execute('ROLLBACK TO fixture')
                db.execute('RELEASE fixture')
        ext.connect_state(query, True)

    def test_connect_restore_cannot_reset_existing_identity(self):
        db = self.connect_db(False)
        db.execute(next(ext.connect_seed()))
        with self.assertRaisesRegex(sqlite3.IntegrityError, 'cannot reset Connect identity'):
            db.execute("UPDATE connect_identity SET state='fresh', sealed=zeroblob(0)")
        self.assertEqual(db.execute('SELECT state, length(sealed) FROM connect_identity').fetchall(),
                         [('ready', 64)])

    def test_registration_survives_revocation_and_rejects_replacement(self):
        db = self.connect_db(False)
        for sql in ext.connect_seed():
            db.execute(sql)
        db.execute('DELETE FROM sessions WHERE id IN (?,?)', (ext.KEEP_DEVICE, ext.DROP_DEVICE))
        for change in ['DELETE FROM connect_registration',
                       'UPDATE connect_registration SET sealed=zeroblob(60)',
                       "UPDATE connect_registration SET generation='',sealed=zeroblob(0),origin_revision=2",
                       "UPDATE connect_identity SET state='fresh',sealed=zeroblob(0),origin_revision=2",
                       "UPDATE connect_registration SET generation='',sealed=zeroblob(0)"]:
            with self.subTest(change=change), self.assertRaises(sqlite3.IntegrityError):
                db.execute(change)
        ext.connect_state(lambda sql: '|'.join(map(str, db.execute(sql).fetchone())), False)

    def test_wrong_registration_after_restore_is_rejected(self):
        db = self.connect_db(False)
        for sql in ext.connect_seed():
            db.execute(sql.replace('ef' * 60, '00' * 60))
        with self.assertRaisesRegex(RuntimeError, 'Connect registration'):
            ext.connect_state(lambda sql: '|'.join(map(str, db.execute(sql).fetchone())), True, True)

    def test_connect_upgrade_requires_explicit_notification_consent(self):
        migrations = ext.ROOT / 'crates/core/migrations/sqlite'
        for enabled, push_only in [(0, 0), (1, 0), (1, 1)]:
            with self.subTest(enabled=enabled, push_only=push_only), closing(sqlite3.connect(':memory:')) as db:
                db.execute('CREATE TABLE connect_invites(push INTEGER)')
                db.execute('INSERT INTO connect_invites VALUES (1),(0)')
                for name in ('0059_connect_settings.sql', '0063_push_only.sql'):
                    db.executescript((migrations / name).read_text())
                db.execute("UPDATE connect_settings SET enabled=?,push_only=?,policy=1,revision=3,origin='https://relay.invalid'",
                           (enabled, push_only))
                db.executescript((migrations / '0064_connect_capabilities.sql').read_text())
                self.assertEqual(db.execute('SELECT remote_access_enabled,mobile_notifications_enabled,revision FROM connect_settings').fetchone(),
                                 (enabled - push_only, push_only, 3))
                if enabled and not push_only:
                    self.assertEqual(db.execute('SELECT push FROM connect_invites').fetchall(), [(0,)])
                with self.assertRaises(sqlite3.IntegrityError):
                    db.execute('UPDATE connect_settings SET enabled=1-enabled')

    def test_connect_settings_are_disabled_on_upgrade_and_verified_on_restore(self):
        db = self.connect_db(False)
        self.assertEqual(db.execute('SELECT enabled,origin,policy,revision,custom_origin,restore_keys,origin_revision FROM connect_settings').fetchall(),
                         [(0, None, 0, 0, 0, 0, 0)])
        for sql in ext.connect_seed():
            db.execute(sql)
        for change in ['enabled=1,remote_access_enabled=1', 'enabled=1,mobile_notifications_enabled=1',
                       'custom_origin=0', 'restore_keys=0', 'origin_revision=2', 'revision=1', 'policy=2', "origin='https://other.invalid'"]:
            with self.subTest(change=change):
                db.execute('SAVEPOINT consent')
                db.execute('UPDATE connect_settings SET ' + change)
                with self.assertRaisesRegex(RuntimeError, 'Connect consent'):
                    ext.connect_state(lambda sql: '|'.join(map(str, db.execute(sql).fetchone())), True, True)
                db.execute('ROLLBACK TO consent')
                db.execute('RELEASE consent')

    def test_new_account_requires_only_its_own_main(self):
        main = dict(id='mine', is_main=True, title='Unum', project=None)
        for rows in ([], [main, dict(main, is_main=False)], [main, main],
                     [dict(main, id='other')], [dict(main, is_main=False)],
                     [dict(main, project='project')], [dict(main, title='other')]):
            with self.subTest(rows=rows), self.assertRaisesRegex(RuntimeError, 'main conversation'):
                ext.require_main(rows, 'owner', 'owner|mine')
        with self.assertRaisesRegex(RuntimeError, 'main conversation'):
            ext.require_main([main], 'owner', 'other|mine')

    def test_direct_alerts_clear_on_logout_without_relay(self):
        db = self.connect_db(False)
        for sql in ext.connect_seed():
            db.execute(sql)
        self.assertEqual(db.execute("SELECT count(*) FROM connect_devices WHERE session_id='parent'").fetchone(), (0,))
        self.assertEqual(db.execute("SELECT count(*) FROM push_subscriptions WHERE session_id='parent'").fetchone(), (1,))
        db.execute("DELETE FROM sessions WHERE id='parent'")
        self.assertEqual(db.execute('SELECT count(*) FROM push_subscriptions').fetchone(), (0,))
        self.assertEqual(db.execute('SELECT count(*) FROM push_targets WHERE claimed=0').fetchone(), (1,))

    def test_complete_roundtrip(self):
        ext.check(self.env)
        self.cleaned()
        core = ('up', '-d', '--timeout', '1', '--no-deps', '--no-build', '--pull', 'never',
                '--force-recreate', 'core')
        self.assertEqual([args for args, _ in self.commands if args[0] == 'up'], [
            ('up', '-d', '--wait', '--no-deps', '--no-build', 'postgres'), core, core])
        self.assertEqual(self.owners, 10)
        self.http.Client.assert_called_once_with(timeout=20, trust_env=False)
        self.client.put.assert_called_once_with('http://127.0.0.1:5001/test', timeout=20)
        self.assertEqual(self.client.get.call_count, 2)
        self.assertEqual(self.popen.call_args.args[0],
                         [sys.executable, 'scripts/mock_llm.py', '--port', '0', '--host', '0.0.0.0'])
        self.assertEqual(self.env['AWS_ENDPOINT'], 'http://host.docker.internal:5001')
        for db, var in ext.DATABASES.items():
            self.assertTrue(self.env[var].endswith('/restored_' + db))
        self.assertEqual(self.source['DATABASE_URL'], 'private')
        events = [(args, data) for args, data in self.commands if args[0] in ('kill', sys.executable)
                  or args[:2] == ('docker', 'wait') or 'pg_dump' in args or data is not None]
        before, kill, wait, *copies, after = events
        self.assertEqual(kill[0], ('kill', '-s', 'SIGKILL', 'core'))
        self.assertEqual(wait[0], ('docker', 'wait', 'old'))
        self.assertEqual([a[-1] for a, _ in copies],
                         ['unum', 'restored_unum', 'hub', 'restored_hub', 'vault', 'restored_vault'])
        for (args, data), phase in [(before, 'before'), (after, 'after')]:
            self.assertEqual(args[-2], phase)
            self.assertEqual(data, self.admin.encode())
        self.assertEqual(before[0][-1], after[0][-1])
        self.assertNotIn(self.admin, self.err.getvalue() + self.out.getvalue())

    def test_reservation_required(self):
        for key in ('NET', 'STACK', 'UNUM_IMAGE_TAG', 'UNUM_COMPOSE_EMPTY'):
            with self.subTest(key=key), self.assertRaises(RuntimeError):
                ext.environment(dict(self.source, **{key: ''}))
        self.empty.write_bytes(b'not empty')
        with self.assertRaises(RuntimeError):
            ext.environment(self.source)
        self.run_cmd.assert_not_called()
        self.popen.assert_not_called()

    def test_no_restore_after_wrong_exit(self):
        self.exit_code = b'0'
        with self.assertRaisesRegex(RuntimeError, 'SIGKILL'):
            ext.check(self.env)
        self.assertFalse(any('pg_dump' in args for args, _ in self.commands))
        self.cleaned()

    def test_failed_dump_never_restarts(self):
        def fail_dump(argv, **kwargs):
            if 'pg_dump' in argv:
                raise subprocess.CalledProcessError(1, 'pg_dump')
            return self.command(argv, **kwargs)

        self.run_cmd.side_effect = fail_dump
        with self.assertRaises(subprocess.CalledProcessError):
            ext.check(self.env)
        self.assertFalse(self.restored)
        self.assertFalse(any('psql' in args and data is not None for args, data in self.commands))
        self.cleaned()

    def test_failed_last_import_never_switches_databases_or_restarts(self):
        def fail_import(argv, **kwargs):
            if 'psql' in argv and argv[-1] == 'restored_vault' and kwargs['input'] is not None:
                raise subprocess.CalledProcessError(1, 'psql')
            return self.command(argv, **kwargs)

        self.run_cmd.side_effect = fail_import
        with self.assertRaises(subprocess.CalledProcessError):
            ext.check(self.env)
        for var in ext.DATABASES.values():
            self.assertNotIn('/restored_', self.env[var])
        self.assertEqual([args[-1] for args, _ in self.commands if args[0] == 'up'], ['postgres', 'core'])
        self.cleaned()

    def test_wrong_durable_state(self):
        self.state = b'1|0|RecoveryKeep'
        with self.assertRaisesRegex(RuntimeError, 'stopped-server'):
            ext.check(self.env)
        self.cleaned()

    def test_duplicate_in_same_batch(self):
        self.reports.append(self.reports[0])
        with self.assertRaisesRegex(RuntimeError, 'recovery reports'):
            ext.check(self.env)
        self.cleaned()

    def test_pool_budget(self):
        self.connections = b'6'
        with self.assertRaisesRegex(RuntimeError, 'hub pool'):
            ext.check(self.env)
        self.cleaned()

    def test_reservation_is_live_owned_and_single_use(self):
        wt = '0123456789ab'
        directory = self.root / 'out/runs/0123456789abcdef'
        directory.mkdir(parents=True)
        (directory / 'owner').write_text(wt)
        (directory / 'incomplete').touch()
        empty = directory / 'empty.env'
        empty.touch()
        record = directory / 'external-2.stack'
        record.write_text(self.source['STACK'] + ' ' + self.source['NET'])
        source = dict(self.source, UNUM_EXTERNAL_RECORD=str(record), UNUM_COMPOSE_EMPTY=str(empty))
        env = ext.environment(source)
        net = self.root / 'net'
        net.touch()
        active = directory / 'active'
        active.touch()
        with patch.object(ext, 'ROOT', self.root), patch('integration.worktree_id', return_value=wt), \
                patch.object(ext, '_lock_path', return_value=net):
            with self.assertRaises(RuntimeError):
                ext.claim(source, env)
            with ext.file_lock(active), ext.file_lock(net):
                ext.claim(source, env)
                with self.assertRaises(FileExistsError):
                    ext.claim(source, env)
        self.run_cmd.assert_not_called()

    def test_no_writable_bind(self):
        self.mounts = [{'Type': 'bind', 'RW': True}]
        with self.assertRaisesRegex(RuntimeError, 'read-only'):
            ext.check(self.env)
        self.cleaned()

    def test_no_volume(self):
        self.mounts.append({'Type': 'volume'})
        with self.assertRaisesRegex(RuntimeError, 'read-only'):
            ext.check(self.env)
        self.cleaned()

    def test_partial_setup_failure(self):
        self.run_cmd.side_effect = [subprocess.CalledProcessError(1, 'up'), Mock(stdout=b'')]
        with self.assertRaises(subprocess.CalledProcessError):
            ext.check(self.env)
        self.assertEqual(self.run_cmd.call_args.args[0][-4:], ('down', '-t', '1', '-v'))
        self.assertFalse(Path(self.env['VAULT_KEY_PATH']).exists())
        for process in self.processes:
            process.wait.assert_called_once()

    def test_fixture_waits_only_for_transient_sharing_violation(self):
        api = Mock()
        busy = PermissionError()
        busy.winerror = 32
        api.CreateFile.side_effect = [busy, 42, busy, PermissionError()]
        with patch.dict(sys.modules, _winapi=api), patch.object(ext.time, 'sleep') as sleep, \
                patch.object(ext.time, 'monotonic', side_effect=[0, 1, 2, 6, 7]):
            ext.wait_for_release(self.empty)
            api.CloseHandle.assert_called_once_with(42)
            with self.assertRaises(PermissionError):
                ext.wait_for_release(self.empty)
            with self.assertRaises(PermissionError):
                ext.wait_for_release(self.empty)
            sleep.assert_called_once()

    def test_port_timeout_escalates(self):
        process = Mock()
        process.poll.return_value = None
        process.wait.side_effect = [subprocess.TimeoutExpired('mock', 3), 1]
        self.popen.side_effect = [process]
        with self.assertRaisesRegex(RuntimeError, 'publish'), ExitStack() as cleanup, \
                patch.object(ext.time, 'monotonic', side_effect=[0, 16, 17, 18]):
            ext.fixture(cleanup, self.root, self.env, 'mock', 'mock.py')
        process.kill.assert_called_once()
        self.assertEqual(process.wait.call_count, 2)

    def test_readiness(self):
        self.client.get.side_effect = [ConnectionError(), Mock(is_success=False), Mock(is_success=True)]
        with patch.object(ext.time, 'sleep'):
            ext.ready(self.client, 'http://127.0.0.1:8123')
        self.assertEqual(self.client.get.call_count, 3)
        with patch.object(ext.time, 'monotonic', side_effect=[0, 21]), self.assertRaises(RuntimeError):
            ext.ready(self.client, 'http://127.0.0.1:8123')


if __name__ == '__main__':
    unittest.main()
