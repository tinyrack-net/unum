"""Fixture transport checks without opening sockets or starting containers."""
import io
import os
import sys
import unittest
from unittest.mock import patch

import browser_test_site
import mcp_test_server
import mock_llm
from ui.mock_fixture import require_mock_url


class FixtureTests(unittest.TestCase):
    servers = ((mock_llm, 'Server'), (browser_test_site, 'http.server.ThreadingHTTPServer'),
               (mcp_test_server, 'ThreadingHTTPServer'))

    def test_bind_and_advertise_assigned_port(self):
        for module, attr in self.servers:
            for args, host, public in [([], '127.0.0.1', '127.0.0.1'),
                                       (['--host', '127.0.0.1'], '127.0.0.1', '127.0.0.1'),
                                       (['--host', '0.0.0.0'], '0.0.0.0', 'host.docker.internal')]:
                with (self.subTest(module=module.__name__, args=args),
                      patch(f'{module.__name__}.{attr}') as server, patch.object(mcp_test_server.Handler, 'public', ''),
                      patch.object(sys, 'argv', ['fixture', '--port', '0', *args]),
                      patch.object(sys, 'stdout', io.StringIO()) as out, patch.object(sys, 'stderr', io.StringIO())):
                    server.return_value.server_port = 34123
                    module.main()
                    self.assertEqual(server.call_args.args[0], (host, 0))
                    self.assertEqual(out.getvalue(), '34123\n')
                    if module is mcp_test_server:
                        self.assertEqual(module.Handler.public, f'http://{public}:34123')

    def test_reject_other_bind_addresses(self):
        for module, attr in self.servers:
            with (self.subTest(module=module.__name__), patch(f'{module.__name__}.{attr}'),
                  patch.object(sys, 'stderr', io.StringIO()),
                  patch.object(sys, 'argv', ['fixture', '--host', 'localhost']), self.assertRaises(SystemExit) as error):
                module.main()
            self.assertEqual(error.exception.code, 2)

    @patch.dict(os.environ, {'MOCK_LLM_PORT': '34123'}, clear=True)
    def test_exact_transport_endpoint(self):
        docker = 'http://host.docker.internal:34123/v1'
        native = 'http://127.0.0.1:34123/v1'
        self.assertEqual(require_mock_url(docker), docker)
        with self.assertRaises(RuntimeError):
            require_mock_url(native)
        os.environ['UNUM_TEST_TRANSPORT'] = 'native'
        self.assertEqual(require_mock_url(native), native)
        for invalid in (docker, native + '/', native + '?x', native.replace('34123', '34124'),
                        native.replace('127.0.0.1', 'localhost'), native.replace('http:', 'https:')):
            with self.subTest(invalid=invalid), self.assertRaises(RuntimeError):
                require_mock_url(invalid)
        for port in ('', '0', '65536', '80@other.invalid'):
            os.environ['MOCK_LLM_PORT'] = port
            with self.subTest(port=port), self.assertRaises(RuntimeError):
                require_mock_url(f'http://127.0.0.1:{port}/v1')
