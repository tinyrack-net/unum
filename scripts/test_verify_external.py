"""Exercise the external scenario with no Docker, sockets or third-party modules."""

from contextlib import ExitStack, redirect_stdout, redirect_stderr
import io
import json
from pathlib import Path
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
            output = b'\xff\r\n' + argv[-1].encode()
        elif 'psql' in argv:
            self.assertIn('ON_ERROR_STOP=1', argv)
            if input is not None:
                self.assertEqual(input, b'\xff\r\n' + argv[-1].removeprefix('restored_').encode())
            else:
                sql = argv[-1]
                if 'pg_namespace' in sql:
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
        elif path in ('envs', 'envs/temporary', 'vault/secrets', 'conversations'):
            data = [dict(name='member' if member else 'desktop')] if self.restored else []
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

    def test_complete_roundtrip(self):
        ext.check(self.env)
        self.cleaned()
        core = ('up', '-d', '--timeout', '1', '--no-deps', '--no-build', '--pull', 'never',
                '--force-recreate', 'core')
        self.assertEqual([args for args, _ in self.commands if args[0] == 'up'], [
            ('up', '-d', '--wait', '--no-deps', '--no-build', 'postgres'), core, core])
        self.assertEqual(self.owners, 10)
        self.http.Client.assert_called_once_with(timeout=20, trust_env=False)
        self.client.put.assert_called_once_with('http://127.0.0.1:5001/test', timeout=3)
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

    def test_port_timeout_escalates(self):
        process = Mock()
        process.poll.return_value = None
        process.wait.side_effect = [subprocess.TimeoutExpired('mock', 3), 1]
        self.popen.side_effect = [process]
        with self.assertRaisesRegex(RuntimeError, 'publish'), ExitStack() as cleanup, \
                patch.object(ext.time, 'monotonic', side_effect=[0, 16]):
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
