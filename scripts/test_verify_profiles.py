"""Transport is explicit, fail-closed and independent of Docker availability."""
import contextlib
import io
import os
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

import integration
import native_integration as host
import verify


def plan(*args):
    out = io.StringIO()
    with patch.object(sys, 'argv', ['verify.py', 'test', '--plan', *args]), \
            patch.object(verify, 'changed', return_value=[]), patch('subprocess.run', side_effect=AssertionError), \
            contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
        verify.main()
    return out.getvalue()


class Profiles(unittest.TestCase):
    def test_all_suites_classified(self):
        self.assertEqual(host.NATIVE - {'mock-envd'}, integration.SUITES - host.CONTAINER_ONLY)
        self.assertEqual(host.selection(['queue*2', 'mock-envd']), ['queue', 'queue', 'mock-envd'])
        for name in host.NATIVE:
            with self.subTest(name=name):
                text = plan(name)
                self.assertIn('scripts/native_integration.py', text)
                self.assertNotIn('scripts/integration.py', text)
                self.assertNotIn('docker compose', text)
                self.assertEqual('Contract only:' in text, name in host.MOCK)

    def test_profiles(self):
        self.assertIn('native_integration.py queue vault mcp-refresh', plan('--profile', 'native'))
        self.assertIn('integration.py queue browser', plan('--profile', 'container'))
        self.assertIn('integration.py external', plan('--profile', 'external'))
        self.assertIn('mock-contract', verify.select(['scripts/mock_envd.py']))
        self.assertIn('mock-envd', plan('--profile', 'native'))
        release = plan('--profile', 'release')
        self.assertIn('scripts/integration.py --full', release)
        self.assertIn('scripts/integration.py external', release)
        self.assertNotIn('publish', release)
        self.assertIn('integration.py queue', plan('--with-docker', 'queue'))
        self.assertIn('UNUM_LOCAL_DISCOVERY=1', plan('scripts'))
        self.assertIn('--tags=chat_goal', plan('--quick', 'flutter:chat_reconnect', '--tag', 'chat_goal'))

    def test_no_implicit_container_or_mixed_fallback(self):
        for args in [('--profile', 'container', 'full', 'desktop-windows'), ('queue', 'e2e'), ('compose',), ('browser',), ('ui-browser',), ('external',),
                     ('--profile', 'native', 'e2e'), ('--profile', 'container', 'mock-envd'),
                     ('--profile', 'external', 'vault'), ('--profile', 'native', '--with-docker'),
                     ('--quick', 'flutter:loading', '--tag', 'a&b')]:
            with self.subTest(args=args), self.assertRaises(SystemExit):
                plan(*args)
        with patch.object(sys, 'argv', ['verify.py', 'test', '--full']), \
                contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            verify.main()

    def test_reject_remote_even_if_cli_installed(self):
        for endpoint in ['ssh://example.invalid', 'tcp://localhost:2375', 'npipe:////other/pipe/docker_engine']:
            with patch.dict(os.environ, DOCKER_HOST=endpoint, DOCKER_CONTEXT=''), self.assertRaises(ValueError):
                integration.local_engine()
        for endpoint in ['unix:///var/run/docker.sock', 'npipe:////./pipe/dockerDesktopLinuxEngine']:
            with patch.dict(os.environ, DOCKER_CONTEXT='test'), patch('subprocess.check_output', return_value=endpoint):
                env = {'DOCKER_CONTEXT': 'test'}
                integration.pin_engine(env)
                self.assertEqual(env, {'DOCKER_HOST': endpoint})

    def test_active_leaf_cancel(self):
        from threading import Event
        import tempfile
        event = Event()
        with tempfile.TemporaryFile() as log, patch.object(event, 'is_set', side_effect=[False, True]), \
                self.assertRaisesRegex(RuntimeError, 'cancelled'):
            host.invoke([sys.executable, '-c', 'import time; time.sleep(10)'], '.', {}, log, event)

    def test_native_workspace_cleanup_even_on_failure(self):
        import tempfile
        from contextlib import contextmanager
        roots = []
        @contextmanager
        def fake_stack(name, ident, run, env, log):
            roots.append(Path(env['UNUM_TEST_ROOT']))
            self.assertTrue(roots[-1].is_dir())
            self.assertEqual(env['UNUM_TEST_TRANSPORT'], 'native')
            self.assertNotIn('DOCKER_HOST', env)
            yield dict(env, BASE='http://127.0.0.1:9999')
        with tempfile.TemporaryDirectory() as tmp, contextlib.chdir(tmp), \
                patch.dict(os.environ, DOCKER_HOST='tcp://example.invalid'), \
                patch('native_build.prepare', side_effect=lambda names, root, env, log: env), \
                patch('native_stack.stack', fake_stack), patch.object(host, 'invoke', side_effect=RuntimeError('leaf')), \
                patch('subprocess.run', side_effect=AssertionError), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(host.execute(['queue', 'queue'], 2), 2)
            self.assertEqual(len(set(roots)), 2)
            self.assertFalse(any(p.exists() for p in roots))
