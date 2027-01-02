"""Loopback-only contracts; no build, browser, device or container required."""

import hashlib
import http.client
import io
import os
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import ExitStack
from pathlib import Path
from unittest.mock import MagicMock, patch

import mock_llm
import native_integration
import native_stack as native
from pg_migrations import CRATES, migrate


def get(url, path='/'):
    conn = http.client.HTTPConnection(url.removeprefix('http://'), timeout=3)
    try:
        conn.request('GET', path)
        with conn.getresponse() as response:
            return response.status, response.read()
    finally:
        conn.close()


class MigrationFixture(unittest.TestCase):
    def test_seed_records_exact_executed_checksums(self):
        db = MagicMock()
        migrate(db)
        calls = [call.args for call in db.execute.call_args_list]
        sql = [args[0] for args in calls]
        self.assertNotIn('CREATE EXTENSION', '\n'.join(sql).upper())
        for schema, crate in [('public', 'core'), ('unum_hub', 'env-hub'), ('unum_vault', 'vault')]:
            with self.subTest(schema=schema):
                start = sql.index(f'SET LOCAL search_path TO {schema}')
                ledger = [(i, args[1]) for i, args in enumerate(calls)
                          if args[0].startswith(f'INSERT INTO {schema}._sqlx_migrations')]
                directory = CRATES / crate / 'migrations'
                paths = sorted(directory.glob('*.sql'))
                self.assertIn(directory / '0001_baseline.sql', paths)
                self.assertEqual(len(ledger), len(paths))
                for (i, row), path in zip(ledger, paths):
                    version, name = path.stem.split('_', 1)
                    raw = path.read_bytes()
                    self.assertGreater(i - 1, start)
                    self.assertEqual(sql[i - 1], raw.decode())
                    self.assertEqual(row, (int(version), name.replace('_', ' '), hashlib.sha384(raw).digest()))


class NativeStack(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.web = self.root / 'web build'
        self.web.mkdir()
        (self.web / 'index.html').write_bytes(b'fixture')
        self.work = self.root / 'workspace'
        self.work.mkdir()
        self.log = io.BytesIO()
        self.env = dict(os.environ, UNUM_TEST_TRANSPORT='native', UNUM_TEST_SERVER=sys.executable,
                        UNUM_TEST_WEB=str(self.web), UNUM_TEST_ROOT=str(self.work),
                        DATABASE_URL='wrong', HUB_DATABASE_URL='wrong', VAULT_DATABASE_URL='wrong',
                        CAPSULE_DB_KEY_FILE='wrong', CORE_SETUP_CODE='wrong', NATIVE_PG_ROOT=str(self.root / 'pg'), VAULT_KEY_FILE='wrong',
                        LLM_API_KEY='wrong', HTTP_PROXY='wrong', MCP_TEST_URL='wrong',
                        TEST_SITE_LOCAL='wrong', MOCK_LLM_PORT='wrong', PRIVATE_VALUE='wrong',
                        UV_CACHE_DIR=str(self.root / 'uv'), ANDROID_HOME=str(self.root / 'sdk'),
                        UNUM_TEST_MODULE=str(self.root / 'module'))

    def stack(self, name, ident=None):
        return native.stack(name, ident or name, self.root, self.env, self.log)

    def peer(self, ident):
        # Mock only socket presence. No running DB, credentials or external files.
        fixture = self.root / 'pg' / ident
        fixture.mkdir(parents=True)
        (fixture / 'port').write_text('54321', encoding='ascii')
        self.enterContext(patch.object(Path, 'is_socket', return_value=True))
        return fixture

    def test_native_postgres_is_required_and_single_use(self):
        with self.assertRaisesRegex(ValueError, 'NATIVE_PG_ROOT'):
            native._postgres({'DATABASE_URL': 'wrong'}, 'queue')
        with self.assertRaises(ValueError):
            native._postgres(self.env, 'queue')
        fixture = self.peer('queue')
        with patch.object(Path, 'is_socket', return_value=False), self.assertRaises(ValueError):
            native._postgres(self.env, 'queue')
        self.assertFalse((fixture / 'claimed').exists())
        native._postgres(self.env, 'queue')
        with self.assertRaises(FileExistsError):
            native._postgres(self.env, 'queue')

    def test_loopback_owner_with_optional_verified_tls(self):
        for ident in ('plain', 'tls'):
            fixture = self.root / 'pg' / ident
            fixture.mkdir(parents=True)
            (fixture / 'port').write_text('54321', encoding='ascii')
            (fixture / 'unum.password').write_bytes(b'mock')
            if ident == 'tls':
                (fixture / 'ca.pem').touch()
            settings = native._postgres(self.env, ident)
            self.assertEqual(set(settings), {'DATABASE_URL'})
            url = settings['DATABASE_URL']
            self.assertTrue(url.startswith('postgres://unum:mock@127.0.0.1:54321/unum?'))
            self.assertIn('sslmode=verify-full&sslrootcert=' if ident == 'tls' else 'sslmode=disable', url)

    def test_native_plan_and_build_isolation(self):
        with patch.dict(os.environ, NATIVE_PG_ROOT='wrong', CAPSULE_DB_KEY_FILE='wrong'):
            build = native_integration.environment()
        self.assertNotIn('NATIVE_PG_ROOT', build)
        self.assertNotIn('CAPSULE_DB_KEY_FILE', build)
        for name in ('mock-envd', 'queue'):
            self.assertIn('PostgreSQL', native_integration.describe(name))
        self.assertNotIn('PostgreSQL', native_integration.describe('ui-models'))

    def test_static_parallel_and_cleanup(self):
        del self.env['UNUM_TEST_SERVER']
        with patch.object(native, '_start', side_effect=AssertionError), self.stack('ui-models') as first:
            with self.stack('ui-motion') as second:
                for key in ('BASE', 'OUT', 'HOME', 'TMPDIR'):
                    self.assertNotEqual(first[key], second[key])
                for child in (first, second):
                    self.assertRegex(child['BASE'], r'^http://127\.0\.0\.1:\d+$')
                    self.assertEqual(get(child['BASE']), (200, b'fixture'))
                    self.assertEqual(get(child['BASE'], '/api/status')[0], 404)
                    self.assertNotIn('MOCK_LLM_PORT', child)
                    self.assertTrue(Path(child['HOME']).is_relative_to(self.work))
                    self.assertEqual(list(Path(child['OUT']).iterdir()), [])
            self.assertFalse(Path(second['HOME']).exists())
            self.assertEqual(get(first['BASE'])[0], 200)
        self.assertEqual(list(self.work.iterdir()), [])
        self.assertTrue(Path(first['OUT']).is_dir())
        with self.assertRaises(OSError):
            get(first['BASE'])

    def test_native_contract_and_minimum_fixtures(self):
        before = self.env.copy()
        for name, expected in [('vault', []), ('mock-envd', ['mock_llm']), ('queue', ['mock_llm']),
                               ('mcp-refresh', ['mcp_test_server']), ('ui-drop', ['mock_llm']),
                               ('ui-mcp', ['mock_llm', 'mcp_test_server']),
                               ('ui-history', ['mock_llm'])]:
            with self.subTest(name=name), patch.object(native, '_start', return_value='45001') as start:
                self.peer(name)
                with self.stack(name) as child:
                    calls = start.call_args_list
                    self.assertEqual([c.args[3] for c in calls], [*expected, 'unum-server'])
                    for call in calls:
                        service = call.args[2]
                        for key in ('PRIVATE_VALUE', 'HTTP_PROXY', 'NATIVE_PG_ROOT', 'HUB_DATABASE_URL', 'VAULT_DATABASE_URL',
                                    'UV_CACHE_DIR', 'ANDROID_HOME', 'UNUM_TEST_SERVER'):
                            self.assertNotIn(key, service)
                        self.assertNotIn('wrong', service.values())
                    settings = calls[-1].args[2]
                    self.assertTrue(settings['DATABASE_URL'].startswith('postgres://unum@localhost:54321/unum?host='))
                    self.assertEqual(Path(settings['VAULT_KEY_FILE']).stat().st_size, 32)
                    for key in ('DATABASE_URL', 'VAULT_KEY_FILE'):
                        self.assertNotIn(key, child)
                        for call in calls[:-1]:
                            self.assertNotIn(key, call.args[2])
                    self.assertNotIn('NATIVE_PG_ROOT', child)
                    self.assertNotIn('CAPSULE_DB_KEY_FILE', calls[-1].args[2])
                    for call in calls[:-1]:
                        self.assertNotIn('LLM_API_KEY', call.args[2])
                        argv = call.args[4]
                        self.assertEqual(argv[argv.index('--host'):][:4], ['--host', '127.0.0.1', '--port', '0'])
                    argv = calls[-1].args[4]
                    self.assertEqual(argv[:3], [sys.executable, '--listen', '127.0.0.1:0'])
                    self.assertTrue(Path(argv[argv.index('--data-dir') + 1]).is_relative_to(self.work))
                    self.assertEqual('--web-dir' in argv, name.startswith('ui-'))
                    port = '45001' if 'mock_llm' in expected else '1'
                    self.assertEqual(calls[-1].args[2]['LLM_BASE_URL'], f'http://127.0.0.1:{port}/v1')
                    for key in ('PATH', 'UV_CACHE_DIR', 'ANDROID_HOME', 'UNUM_TEST_MODULE'):
                        self.assertEqual(child[key], self.env[key])
                    self.assertNotIn('wrong', child.values())
                    for key, fixture in [('MCP_TEST', 'mcp_test_server'), ('TEST_SITE', 'browser_test_site')]:
                        self.assertEqual(key + '_URL' in child, fixture in expected)
                        if fixture in expected:
                            self.assertEqual(child[key + '_LOCAL'], child[key + '_URL'])
        self.assertEqual(before, self.env)

    @unittest.skipUnless(sys.platform == 'linux', 'Linux desktop runtime')
    def test_short_private_webkit_runtime(self):
        self.peer('desktop-linux')
        with patch.object(native, '_start', return_value='45123'), self.stack('desktop-linux') as child:
            runtime = Path(child['XDG_RUNTIME_DIR'])
            self.assertLess(len(str(runtime)), 30)
            self.assertEqual(runtime.stat().st_mode & 0o777, 0o700)
            self.assertEqual(child['TMPDIR'], str(runtime))
        self.assertFalse(runtime.exists())

    def test_fixture_port_does_not_require_reverse_dns(self):
        with patch.object(socket, 'getfqdn', side_effect=AssertionError('unexpected DNS lookup')), \
                mock_llm.Server(('127.0.0.1', 0), mock_llm.Handler) as server:
            self.assertEqual((server.server_name, server.server_port), server.socket.getsockname())
            self.assertGreater(server.server_port, 0)

    def test_failure_after_real_fixture_reaps_it(self):
        self.peer('queue')
        start = native._start
        ports = []

        def fail(*args, **kwargs):
            if kwargs.get('server'):
                raise RuntimeError('startup failure')
            port = start(*args, **kwargs)
            ports.append(int(port))
            self.assertEqual(get(f'http://127.0.0.1:{port}', '/v1/models')[0], 200)
            return port

        with patch.object(native, '_start', fail), self.assertRaisesRegex(RuntimeError, 'startup failure'):
            with self.stack('queue'):
                self.fail('unexpected readiness')
        with self.assertRaises(OSError):
            socket.create_connection(('127.0.0.1', ports[0]), timeout=1).close()
        self.assertEqual(list(self.work.iterdir()), [])

    def test_server_stdout_is_private_and_drained(self):
        self.peer('vault')
        script = '''
import http.server
import socketserver
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200 if self.path == '/api/status' else 404)
        self.end_headers()
# The readiness stub needs a TCP listener, not HTTPServer's reverse DNS.
server = socketserver.TCPServer(('127.0.0.1', 0), Handler)
print('private setup value')
print('unum-server listening addr=127.0.0.1:' + str(server.server_address[1]), flush=True)
print('private' * 30000, flush=True)
server.serve_forever()
'''
        start = native._start

        def substitute(cleanup, work, env, label, argv, **kwargs):
            return start(cleanup, work, env, label, [sys.executable, '-c', script], **kwargs)

        with patch.object(native, '_start', substitute), self.assertRaisesRegex(ValueError, 'leaf'):
            with self.stack('vault') as child:
                self.assertEqual(get(child['BASE'], '/api/status')[0], 200)
                raise ValueError('leaf')
        self.assertNotIn(b'private', self.log.getvalue())
        self.assertEqual(list(self.work.iterdir()), [])

    def test_bad_announcement_never_echoed(self):
        with self.assertRaisesRegex(RuntimeError, 'failed to announce') as error, ExitStack() as cleanup:
            service, _ = native._environment(self.env, self.work)
            native._start(cleanup, self.work, service, 'fixture', [sys.executable, '-c', "print('private')"])
        self.assertNotIn('private', str(error.exception))

    @unittest.skipUnless(os.name == 'posix', 'POSIX process groups')
    def test_stop_accepts_an_exited_unreaped_group(self):
        def child(code):
            proc = subprocess.Popen([sys.executable, '-c', code], stdout=subprocess.PIPE,
                                    start_new_session=True)
            self.addCleanup(proc.stdout.close)
            self.addCleanup(proc.wait)
            self.addCleanup(proc.kill)
            return proc

        # Leave a real zombie: EOF means it is exiting, and nothing here reaps it.
        proc = child('pass')
        proc.stdout.read()
        time.sleep(0.2)
        self.assertIsNone(proc.returncode)
        native._stop(proc)
        self.assertEqual(proc.returncode, 0)

        # Exercise the macOS error on every POSIX host.
        proc = child('pass')
        proc.stdout.read()
        time.sleep(0.2)
        with patch.object(os, 'killpg', side_effect=PermissionError):
            native._stop(proc)
        self.assertEqual(proc.returncode, 0)

        # A live group that cannot be signalled is still an error.
        proc = child('import time; time.sleep(60)')
        with patch.object(os, 'killpg', side_effect=PermissionError), self.assertRaises(PermissionError):
            native._stop(proc)

    def test_fail_closed(self):
        for name in ('browser', 'ui-browser', 'external', 'e2e'):
            with self.assertRaises(ValueError), self.stack(name):
                self.fail('excluded suite')
        with self.assertRaises(ValueError), self.stack('vault', '../outside'):
            self.fail('unsafe identifier')
        (self.root / 'vault.out').mkdir()
        with self.assertRaises(FileExistsError), self.stack('vault'):
            self.fail('reused output')
        self.env['UNUM_TEST_SERVER'] = 'relative'
        with self.assertRaises(ValueError), self.stack('vault'):
            self.fail('relative executable')
