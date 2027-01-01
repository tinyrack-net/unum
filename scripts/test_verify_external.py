# /// script
# dependencies = ["psycopg[binary]>=3.2"]
# ///
"""Mock Docker, run Connect SQL on isolated PostgreSQL.

python3 tools/pg-capsule-fixture/workspace.py --root <pg18-usr> -- uv run scripts/test_verify_external.py
"""

from contextlib import ExitStack, redirect_stdout, redirect_stderr
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import MagicMock, Mock, patch
from uuid import uuid4

import external_check as ext
from pg_migrations import CORE, migrate


CLUSTER = os.environ.get('UNUM_TEST_CLUSTER_URL')
if CLUSTER:
    import psycopg


def fresh_database(template='template0'):
    # Same peer-only fixture boundary as unum_test_db::fresh; never use DATABASE_URL.
    if not CLUSTER:
        raise unittest.SkipTest('requires tools/pg-capsule-fixture/workspace.py and uv run')
    pattern = r'postgres://unum_test@localhost:\d+/unum_test\?host=/tmp/unum-workspace-[\w-]+/s&sslmode=disable'
    if not re.fullmatch(pattern, CLUSTER):
        raise RuntimeError('private test cluster required')
    name = 'test_' + uuid4().hex
    with psycopg.connect(CLUSTER, autocommit=True) as admin:
        verified, = admin.execute("""SELECT current_database()='unum_test' AND session_user='unum_test'
            AND inet_server_addr() IS NULL AND rolcreatedb AND NOT rolsuper AND NOT rolcreaterole
            AND to_regclass('public.unum_disposable') IS NOT NULL FROM pg_roles WHERE rolname=current_user""").fetchone()
        if not verified:
            raise RuntimeError('refusing non-fixture cluster')
        admin.execute(psycopg.sql.SQL('CREATE DATABASE {} OWNER unum TEMPLATE {}').format(
            psycopg.sql.Identifier(name), psycopg.sql.Identifier(template)))
    return psycopg.connect(CLUSTER, dbname=name, user='unum', autocommit=True)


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
        self.connections = b'5|3|1|1'
        self.state = b'1|1|RecoveryKeep'
        self.mounts = [dict(Type='bind', RW=False), dict(Type='volume', RW=False,
                       Destination='/var/run/postgresql', Name=self.env['STACK'] + '_postgres-socket')]
        self.pg_mode = 'none'
        self.project = self.env['STACK']
        self.owner = b't'
        self.imports = []
        self.schemas = b'public,unum_hub,unum_vault'
        self.ledgers = {name: name.encode() for name in ('public', 'unum_hub', 'unum_vault')}
        self.http_body = '1'
        self.enterContext(patch.object(ext, 'sealed_connect_fixture', return_value='ba' * 93))
        self.wal = self.enterContext(patch.object(ext, 'check_upload_crash'))

    def container(self, service):
        return ('c' if service == 'postgres' else 'e' if self.restored else 'd') * 64

    def connect_db(self, version=None):
        db = self.enterContext(fresh_database())
        if version is None:
            version = max(int(path.stem.split('_', 1)[0]) for path in (CORE / 'migrations/postgres').glob('*.sql'))
        migrate(db, version)
        db.execute("""INSERT INTO sessions(id,owner_id,name,token_hash,created_at,last_seen)
                      SELECT 'parent',id,'member','invalid',1,1 FROM accounts WHERE is_primary=1""")
        return db

    def seeded_db(self):
        db = self.connect_db()
        for sql in ext.connect_seed():
            db.execute(sql)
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
            overlay = Path(env['VAULT_KEY_PATH']).parent / 'test.yaml'
            files = ('deploy/compose.yaml', 'deploy/compose.test.yaml', 'deploy/compose.no-cdp-test.yaml',
                     'deploy/compose.browser-disabled.yaml', 'deploy/compose.s3.yaml', str(overlay))
            end = 6 + 2 * len(files)
            self.assertEqual(argv[6:end], tuple(a for f in files for a in ('-f', f)))
            config = overlay.read_text(encoding='utf-8')
            self.assertIn('volumes: !override\n      - postgres-socket:/var/run/postgresql:ro', config)
            self.assertIn('read_only: true', config)
            self.assertNotIn('DATABASE_URL', config)
            self.assertFalse({'DATABASE_URL', 'HUB_DATABASE_URL', 'VAULT_DATABASE_URL',
                              'POSTGRES_PASSWORD', 'CAPSULE_DB_KEY_PATH'} & env.keys())
            argv = argv[end:]
        self.commands.append((argv, input))
        output = b''
        if argv[0] == 'port':
            self.restored = self.imports == [b'core']
            output = b'127.0.0.1:8124' if self.restored else b'127.0.0.1:8123'
        elif argv[0] == 'ps':
            output = self.container(argv[-1]).encode()
        elif argv[:2] == ('docker', 'inspect'):
            service = 'postgres' if argv[-1] == self.container('postgres') else 'core'
            labels = {'com.docker.compose.project': self.project, 'com.docker.compose.service': service}
            output = json.dumps([dict(Id=self.container(service), Config=dict(Labels=labels, Image='postgres:18.7'),
                                      HostConfig=dict(ReadonlyRootfs=True, NetworkMode=self.pg_mode),
                                      State=dict(Running=True), RestartCount=0, Mounts=self.mounts)]).encode()
        elif argv[:2] == ('docker', 'wait'):
            output = self.exit_code
        elif 'pg_dump' in argv:
            self.assertEqual(argv[2:], ('--user', '65532:65532', 'postgres', 'pg_dump', '-h',
                                        '/var/run/postgresql', '-U', 'core', '--create', 'core'))
            output = b'\xff\r\n' + argv[-1].encode()
        elif 'psql' in argv:
            self.assertIn('ON_ERROR_STOP=1', argv)
            db = argv[argv.index('-d') + 1]
            self.assertIn(db, ('core', 'postgres'))
            role = db
            self.assertEqual(argv[argv.index('-U') + 1], role)
            self.assertEqual(argv[2:8], ('--user', 'postgres' if role == 'postgres' else '65532:65532',
                                         'postgres', 'psql', '-X', '-h'))
            self.assertEqual(argv[8], '/var/run/postgresql')
            if input is not None:
                self.assertEqual(db, 'postgres')
                self.assertFalse(self.imports)
                self.assertEqual(input, b'\xff\r\ncore')
                self.assertEqual(self.commands[-3][0][-1], 'ALTER DATABASE core ALLOW_CONNECTIONS false')
                self.assertEqual(self.commands[-2][0][-1], 'ALTER DATABASE core RENAME TO original_core')
                self.imports.append(b'core')
                if hasattr(self, 'db'):
                    # Copy both Connect schemas together, including triggers and constraints.
                    original = self.db.info.dbname
                    self.db.close()
                    self.db = self.enterContext(fresh_database(original))
            else:
                sql = argv[-1]
                self.assertEqual(db == 'postgres', sql.startswith('ALTER DATABASE'))
                if sql.startswith('UPDATE connect_identity') and not hasattr(self, 'db'):
                    self.db = self.connect_db()
                    migration = ext.ROOT / 'crates/vault/migrations/postgres/0007_connect_keys.sql'
                    self.db.execute('CREATE SCHEMA unum_vault')
                    self.db.execute('SET search_path TO unum_vault')
                    self.db.execute(migration.read_text(encoding='utf-8'))
                    self.db.execute('RESET search_path')
                if sql.startswith('INSERT INTO sessions') or 'connect_' in sql or 'push_targets' in sql or 'push_subscriptions' in sql:
                    self.assertEqual(db, 'core')
                    if 'vault_connect_keys' in sql:
                        self.assertIn('unum_vault.vault_connect_keys', sql)
                    cursor = self.db.execute(sql)
                    row = cursor.fetchone() if cursor.description else None
                    if row:
                        output = '|'.join(map(str, row)).encode()
                elif sql.startswith('SELECT c.owner_id, c.id FROM conversations'):
                    name = 'member' if self.owners == 10 else f'growth{self.owners - 1}'
                    self.assertIn(f"a.email='{name}@example.test' AND c.is_main=1", sql)
                    output = f'{self.owners}|main-{self.owners}'.encode()
                elif 'server_version_num' in sql:
                    self.assertIn('datdba', sql)
                    self.assertIn('rolsuper', sql)
                    output = self.owner
                elif 'pg_namespace' in sql:
                    output = self.schemas
                elif '_sqlx_migrations' in sql:
                    self.assertIn('bool_and(success)', sql)
                    schema = re.search(r'FROM (\w+)\._sqlx_migrations', sql)[1]
                    output = self.ledgers[schema]
                elif 'pg_stat_activity' in sql:
                    self.assertIn('pid<>pg_backend_pid()', sql)
                    self.assertIn('client_addr IS NULL', sql)
                    self.assertIn('usename=current_user', sql)
                    for name in ('core', 'hub', 'vault'):
                        self.assertIn(f"application_name='unum-{name}'", sql)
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
            self.assertEqual(self.db.execute('DELETE FROM sessions WHERE id=%s', (ident,)).rowcount, 1)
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
        elif path == 'capsules/site/http':
            self.assertEqual(body, dict(revision=1, request=dict(method='POST', path='/api/test')))
            data = dict(revision=1, response=dict(status=200, body=self.http_body))
        elif path.endswith('/run'):
            self.assertNotIn('generation', body)
            data = dict(html='<p>Restored</p>' if 'site' in path else ('7' if self.restored else '13'))
        elif path.endswith('/manage'):
            self.assertNotIn('generation', body)
            data = dict(revision=3) if body['op'] == 'restore' else dict(id='copy')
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
        db = self.seeded_db()

        def query(sql):
            return '|'.join(map(str, db.execute(sql).fetchone()))

        db.execute('DELETE FROM sessions WHERE id=%s', (ext.DROP_DEVICE,))
        ext.connect_state(query, True)
        for sql, error in [
            ('DELETE FROM connect_identity', 'identity'),
            ("UPDATE connect_identity SET sealed=decode(repeat('00',64),'hex')", 'identity'),
            ("UPDATE connect_deliveries SET sealed=decode(repeat('00',61),'hex')", 'mapping'),
            ('UPDATE connect_devices SET push=0', 'mapping'),
            ('UPDATE connect_devices SET remote=0', 'mapping'),
            ("UPDATE accounts SET status='disabled'", 'mapping'),
            ('DELETE FROM connect_delivery_targets WHERE device_id NOT IN (SELECT device_id FROM connect_deliveries)', 'cleanup'),
            ('DELETE FROM connect_remote_targets WHERE device_id NOT IN (SELECT device_id FROM connect_remotes)', 'cleanup'),
        ]:
            with self.subTest(sql=sql):
                with db.transaction(force_rollback=True):
                    db.execute(sql)
                    with self.assertRaisesRegex(RuntimeError, error):
                        ext.connect_state(query, True)
        ext.connect_state(query, True)

    def test_connect_restore_cannot_reset_existing_identity(self):
        db = self.connect_db()
        db.execute(next(ext.connect_seed()))
        with self.assertRaisesRegex(psycopg.errors.RaiseException, 'cannot reset Connect identity'):
            db.execute("UPDATE connect_identity SET state='fresh', sealed=''::bytea")
        self.assertEqual(db.execute('SELECT state, length(sealed) FROM connect_identity').fetchall(),
                         [('ready', 64)])

    def test_registration_survives_revocation_and_rejects_replacement(self):
        db = self.seeded_db()
        db.execute('DELETE FROM sessions WHERE id IN (%s,%s)', (ext.KEEP_DEVICE, ext.DROP_DEVICE))
        for change in ['DELETE FROM connect_registration',
                       "UPDATE connect_registration SET sealed=decode(repeat('00',60),'hex')",
                       "UPDATE connect_registration SET generation='',sealed=''::bytea,origin_revision=2",
                       "UPDATE connect_registration SET generation='',sealed=''::bytea"]:
            with self.subTest(change=change), self.assertRaisesRegex(psycopg.errors.RaiseException, 'Connect registration is immutable'):
                db.execute(change)
        with self.assertRaisesRegex(psycopg.errors.RaiseException, 'cannot reset Connect identity'):
            db.execute("UPDATE connect_identity SET state='fresh',sealed=''::bytea,origin_revision=2")
        ext.connect_state(lambda sql: '|'.join(map(str, db.execute(sql).fetchone())), False)

    def test_wrong_registration_after_restore_is_rejected(self):
        db = self.connect_db()
        for sql in ext.connect_seed():
            db.execute(sql.replace('ef' * 60, '00' * 60))
        with self.assertRaisesRegex(RuntimeError, 'Connect registration'):
            ext.connect_state(lambda sql: '|'.join(map(str, db.execute(sql).fetchone())), True, True)

    def test_connect_upgrade_requires_explicit_notification_consent(self):
        migration = CORE / 'migrations/postgres/0064_connect_capabilities.sql'
        for enabled, push_only in [(0, 0), (1, 0), (1, 1)]:
            with self.subTest(enabled=enabled, push_only=push_only):
                db = self.connect_db(63)
                db.execute("""INSERT INTO connect_invites(id,owner_id,approver_id,secret_hash,expires_at,push,remote)
                              SELECT flag::text,owner_id,id,'invalid',4102444800,flag,1
                              FROM sessions CROSS JOIN (VALUES (0),(1)) AS flags(flag)""")
                db.execute("UPDATE connect_settings SET enabled=%s,push_only=%s,policy=1,revision=3,origin='https://relay.invalid'",
                           (enabled, push_only))
                db.execute(migration.read_text(encoding='utf-8'))
                self.assertEqual(db.execute('SELECT remote_access_enabled,mobile_notifications_enabled,revision FROM connect_settings').fetchone(),
                                 (enabled - push_only, push_only, 3))
                self.assertEqual(db.execute('SELECT push FROM connect_invites ORDER BY push').fetchall(),
                                 [(0,)] if enabled and not push_only else [(0,), (1,)])
                with self.assertRaises(psycopg.errors.CheckViolation):
                    db.execute('UPDATE connect_settings SET enabled=1-enabled')

    def test_connect_settings_are_disabled_on_upgrade_and_verified_on_restore(self):
        db = self.connect_db()
        self.assertEqual(db.execute('SELECT enabled,origin,policy,revision,custom_origin,restore_keys,origin_revision FROM connect_settings').fetchall(),
                         [(0, None, 0, 0, 0, 0, 0)])
        for sql in ext.connect_seed():
            db.execute(sql)
        for change in ['enabled=1,remote_access_enabled=1', 'enabled=1,mobile_notifications_enabled=1',
                       'custom_origin=0', 'restore_keys=0', 'origin_revision=2', 'revision=1', 'policy=2', "origin='https://other.invalid'"]:
            with self.subTest(change=change):
                with db.transaction(force_rollback=True):
                    db.execute('UPDATE connect_settings SET ' + change)
                    with self.assertRaisesRegex(RuntimeError, 'Connect consent'):
                        ext.connect_state(lambda sql: '|'.join(map(str, db.execute(sql).fetchone())), True, True)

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
        db = self.seeded_db()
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
        self.wal.assert_called_once()
        self.assertEqual(self.wal.call_args.args[2:], ('e' * 64, 'c' * 64, 5001))
        self.assertEqual(self.owners, 10)
        self.http.Client.assert_called_once_with(timeout=20, trust_env=False)
        self.client.put.assert_called_once_with('http://127.0.0.1:5001/test', timeout=20)
        self.assertEqual(self.client.get.call_count, 2)
        self.assertEqual(self.popen.call_args.args[0],
                         [sys.executable, 'scripts/mock_llm.py', '--port', '0', '--host', '0.0.0.0'])
        self.assertEqual(self.env['AWS_ENDPOINT'], 'http://host.docker.internal:5001')
        self.assertEqual(self.imports, [b'core'])
        self.assertEqual(self.source['DATABASE_URL'], 'private')
        events = [(args, data) for args, data in self.commands if args[0] == sys.executable
                  or args[:2] in (('docker', 'kill'), ('docker', 'wait')) or 'pg_dump' in args or data is not None]
        before, kill, wait, *copies, after = events
        self.assertEqual(kill[0], ('docker', 'kill', '-s', 'SIGKILL', 'd' * 64))
        self.assertEqual(wait[0], ('docker', 'wait', 'd' * 64))
        self.assertEqual([a[-1] for a, _ in copies],
                         ['core', 'postgres'])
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

    def test_kill_targets_only_original_container(self):
        stack = ext.Stack(self.root, self.env)
        self.env['VAULT_KEY_PATH'] = str(self.empty)
        self.exit_code = b'0'
        with self.assertRaisesRegex(RuntimeError, 'SIGKILL'):
            stack.restore('d' * 64)
        self.assertEqual([args for args, _ in self.commands], [
            ('ps', '-q', 'core'), ('docker', 'kill', '-s', 'SIGKILL', 'd' * 64),
            ('docker', 'wait', 'd' * 64)])

    def test_replaced_core_never_killed_or_removed(self):
        stack = ext.Stack(self.root, self.env)
        self.env['VAULT_KEY_PATH'] = str(self.empty)
        with self.assertRaisesRegex(RuntimeError, 'Core replaced'):
            stack.restore('f' * 64)
        stack.teardown()
        self.assertEqual(self.commands, [(('ps', '-q', 'core'), None)])

    def test_no_restore_after_wrong_exit(self):
        self.exit_code = b'0'
        with self.assertRaisesRegex(RuntimeError, 'SIGKILL'):
            ext.check(self.env)
        self.assertFalse(any('pg_dump' in args for args, _ in self.commands))
        self.cleaned()

    def test_single_dump_restore(self):
        self.env['VAULT_KEY_PATH'] = str(self.empty)
        ext.Stack(self.root, self.env).restore('d' * 64)
        self.assertEqual(self.imports, [b'core'])
        self.assertEqual(sum('pg_dump' in args for args, _ in self.commands), 1)
        queries = [args[-1] for args, _ in self.commands if '_sqlx_migrations' in args[-1]]
        self.assertEqual(len(queries), 6)
        for schema in self.ledgers:
            self.assertEqual(sum(f'FROM {schema}._sqlx_migrations' in sql for sql in queries), 2)

    def test_failed_dump_never_restarts(self):
        def fail_dump(argv, **kwargs):
            if 'pg_dump' in argv and argv[-1] == 'core':
                raise subprocess.CalledProcessError(1, 'pg_dump')
            return self.command(argv, **kwargs)

        self.run_cmd.side_effect = fail_dump
        with self.assertRaises(subprocess.CalledProcessError):
            ext.check(self.env)
        self.assertFalse(self.restored)
        self.assertFalse(any(args[-1].startswith('ALTER DATABASE') for args, _ in self.commands))
        self.assertFalse(any('psql' in args and data is not None for args, data in self.commands))
        self.cleaned()

    def test_failed_import_never_restarts(self):
        def fail_import(argv, **kwargs):
            if 'psql' in argv and kwargs['input'] == b'\xff\r\ncore':
                raise subprocess.CalledProcessError(1, 'psql')
            return self.command(argv, **kwargs)

        self.run_cmd.side_effect = fail_import
        with self.assertRaises(subprocess.CalledProcessError):
            ext.check(self.env)
        self.assertEqual(self.imports, [])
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
        self.connections = b'9|2|6|1'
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

    def test_wrong_postgres_network(self):
        self.pg_mode = 'bridge'
        with self.assertRaisesRegex(RuntimeError, 'isolated PostgreSQL'):
            ext.check(self.env)
        self.cleaned()

    def test_wrong_project(self):
        self.project = 'other'
        with self.assertRaisesRegex(RuntimeError, 'Unexpected postgres'):
            ext.check(self.env)
        self.assertFalse(any(args[0] in ('exec', 'down') for args, _ in self.commands))
        self.assertFalse(Path(self.env['VAULT_KEY_PATH']).exists())

    def test_not_ordinary_owner(self):
        self.owner = b'f'
        with self.assertRaisesRegex(RuntimeError, 'ordinary database owner'):
            ext.check(self.env)
        self.cleaned()

    def test_unexpected_schema(self):
        self.schemas += b',extra'
        with self.assertRaisesRegex(RuntimeError, 'application schemas'):
            ext.check(self.env)
        self.cleaned()

    def test_unidentified_pool(self):
        self.connections = b'6|3|1|1'
        with self.assertRaisesRegex(RuntimeError, 'Unexpected pooled'):
            ext.check(self.env)
        self.cleaned()

    def test_missing_migrations(self):
        self.ledgers['unum_hub'] = b''
        with self.assertRaisesRegex(RuntimeError, 'unum_hub migrations'):
            ext.check(self.env)
        self.cleaned()

    def test_changed_ledger_before_restart(self):
        def corrupt(argv, **kwargs):
            if self.imports:
                self.ledgers['unum_vault'] = b'changed'
            return self.command(argv, **kwargs)

        self.run_cmd.side_effect = corrupt
        self.env['VAULT_KEY_PATH'] = str(self.empty)
        with self.assertRaisesRegex(RuntimeError, 'migration ledgers changed'):
            ext.Stack(self.root, self.env).restore('d' * 64)
        self.assertEqual(self.imports, [b'core'])
        self.assertFalse(self.restored)

    def test_stateless_http(self):
        stack = ext.Stack(self.root, self.env)
        stack.base = 'http://127.0.0.1:8123'
        admin = ext.API(stack, self.client)
        admin.token = self.admin
        ext.stateless_request(admin)
        self.assertEqual(self.client.request.call_count, 2)
        self.http_body = '2'
        with self.assertRaisesRegex(RuntimeError, 'stateless capsule'):
            ext.stateless_request(admin)

    def test_wrong_socket(self):
        self.mounts[1]['Name'] = 'other_postgres-socket'
        with self.assertRaisesRegex(RuntimeError, 'read-only'):
            ext.check(self.env)
        self.cleaned()

    def test_no_writable_bind(self):
        self.mounts[0]['RW'] = True
        with self.assertRaisesRegex(RuntimeError, 'read-only'):
            ext.check(self.env)
        self.cleaned()

    def test_no_extra_volume(self):
        self.mounts.append({'Type': 'volume', 'RW': False})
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
    if not CLUSTER:
        sys.exit('Run with tools/pg-capsule-fixture/workspace.py (see module docstring)')
    unittest.main()
