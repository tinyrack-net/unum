"""Offline regression checks. The live API suite is mock_envd.py --contract."""
import ast
import base64
import json
import os
from pathlib import Path
import unittest
from unittest.mock import Mock, patch
from uuid import UUID

import mock_envd as mock
from ui import env_fixture

BASE = 'http://127.0.0.1:12345'
NATIVE = dict(BASE=BASE, UNUM_TEST_TRANSPORT='native')


class Contract(unittest.TestCase):
    def setUp(self):
        self.workspace = mock.Workspace()

    def result(self, op, **args):
        request = dict(type='request', id='a28b169f-8389-42e3-876b-e1bf8014271c', op=dict(op=op, **args))
        response = self.workspace.response(request)
        self.assertEqual(response['type'], 'response')
        self.assertEqual(response['id'], request['id'])
        return response['result']

    def value(self, op, **args):
        result = self.result(op, **args)
        self.assertEqual(result['status'], 'ok')
        return result['value']

    def test_only_exact_ui_literals(self):
        source = Path(__file__).with_name('ui') / 'projects.py'
        literals = [n.value for n in ast.walk(ast.parse(source.read_text(encoding='utf-8')))
                    if isinstance(n, ast.Constant)]
        self.assertIn(mock.SEED, literals)
        for cmd in ('pwd', 'uname -a ', 'uname -a\n', 'uname -a; id', 'printf test > /workspace/approval',
                    mock.SEED + ' ', mock.SEED.replace('site', 'other')):
            with self.subTest(cmd=cmd):
                self.assertEqual(self.result('exec', cmd=cmd)['status'], 'err')
        self.assertEqual(self.workspace.dirs, {mock.HOME})
        value = self.value('exec', cmd='uname -a', cwd=None, env=[], stdin=None, timeout_sec=None)
        self.assertEqual(value['stdout'], 'Linux mock-envd fixture\n')
        self.assertEqual(value['exit_code'], 0)

    def test_no_host_fallback_or_mutations(self):
        with patch('builtins.open', side_effect=AssertionError), patch('subprocess.Popen', side_effect=AssertionError), \
                patch('os.system', side_effect=AssertionError), patch.dict(os.environ, {}, clear=True):
            for args in [dict(cwd='/'), dict(stdin='input'), dict(env=[['TEST', 'value']]),
                         dict(timeout_sec=2), dict(unknown=True)]:
                self.assertEqual(self.result('exec', cmd=mock.SEED, **args)['status'], 'err')
            for op in ('write_bytes', 'write_file', 'mcp_call', 'mcp_get', 'mcp_update', 'status',
                       'read_bytes', 'read_file', 'list_dir', 'create_dir', 'stat', 'unknown'):
                self.assertEqual(self.result(op, path='/workspace/../etc/os-release')['status'], 'err')
            self.assertEqual(self.result('read_bytes', path='/etc/passwd')['status'], 'err')
            self.assertEqual(self.result('write_file', path='/etc/os-release', content='other')['status'], 'err')
            data = self.value('read_bytes', path='/etc/os-release')['data']
            self.assertEqual(base64.b64decode(data, validate=True), mock.OS_RELEASE)
            self.assertEqual(self.workspace.dirs, {mock.HOME})

    def test_project_and_isolation(self):
        self.value('exec', cmd=mock.SEED)
        self.assertEqual(self.value('home')['path'], '/workspace')
        self.assertTrue(self.value('stat', path='/workspace/Documents')['is_dir'])
        self.assertEqual(self.value('create_dir', path='/workspace/new-site')['kind'], 'done')
        for path in ('/workspace/new-site', '/workspace/site', '/workspace/other'):
            self.assertEqual(self.result('create_dir', path=path)['status'], 'err')
        path = '/workspace/site/AGENTS.md'
        self.assertEqual(self.value('read_file', path=path, max_bytes=3),
                         dict(kind='file', content='Use', truncated=True))
        self.assertEqual(self.value('read_file', path=path)['content'], 'Use British spelling.\n')
        self.workspace = mock.Workspace()
        self.assertEqual(self.result('read_file', path=path)['status'], 'err')
        self.assertEqual(self.value('list_dir', path=mock.HOME)['entries'], [])

    def test_folder_windows_and_hidden_subtrees(self):
        self.value('exec', cmd=mock.SEED)
        for hidden in (False, True):
            page = dict(offset=0, limit=128, hidden=hidden)
            full = self.value('list_dir', path=mock.HOME, page=page)
            self.assertEqual('.cache' in full['names'], hidden)
            self.assertIn('site', full['names'])
            page.update(offset=1, limit=2)
            self.assertEqual(self.value('list_dir', path=mock.HOME, page=page),
                             dict(kind='folders', names=full['names'][1:3], total=len(full['names'])))
            args = dict(root=mock.HOME, query='DESIGN', hidden=hidden)
            results = self.value('search_dirs', **args, cursor=None)
            self.assertEqual('/workspace/.cache/design-hidden' in results['paths'], hidden)
            self.assertIn('/workspace/Workspaces/tinyrack/design', results['paths'])
            self.assertEqual(self.result('search_dirs', **args, cursor='unknown')['status'], 'err')

    def test_invalid_frames_cannot_seed(self):
        for frame in [None, {}, dict(type='request', id='not-a-uuid'),
                      dict(type='other', id=str(UUID(int=1)))]:
            if frame:
                frame['op'] = dict(op='exec', cmd=mock.SEED)
            with self.assertRaises(ValueError):
                self.workspace.response(frame)
        self.assertEqual(self.workspace.dirs, {mock.HOME})

    def test_socket_hello_and_replies(self):
        frames = [dict(type='request', id=str(UUID(int=i)), op=dict(op='exec', cmd=cmd))
                  for i, cmd in enumerate(['uname -a', 'unknown'])]
        with patch.object(mock, 'socket') as connect:
            ws = connect.return_value.__enter__.return_value
            ws.__iter__.return_value = [json.dumps(f) for f in frames]
            mock.serve(BASE, 'fixture')
            connect.assert_called_once_with(BASE, '/envd/connect?name=test-linux', 'fixture')
            hello, ok, err = [json.loads(call.args[0]) for call in ws.send.call_args_list]
            self.assertEqual(hello['type'], 'hello')
            self.assertEqual(hello['protocol_version'], 1)
            self.assertEqual(hello['env_name'], env_fixture.NAME)
            self.assertTrue(hello['read_bytes'] and hello['create_dir'] and hello['search_dirs'])
            self.assertFalse(hello['write_bytes'])
            self.assertEqual((ok['id'], ok['result']['status']), (frames[0]['id'], 'ok'))
            self.assertEqual((err['id'], err['result']['status']), (frames[1]['id'], 'err'))


class NativePair(unittest.TestCase):
    def test_only_matching_loopback(self):
        with patch.dict(os.environ, NATIVE, clear=True), patch('http.client.HTTPConnection') as api, \
                patch('subprocess.Popen') as child:
            for base in ('http://localhost:12345', BASE + '/path', 'http://127.0.0.1:12346',
                         'http://127.0.0.1:65536', 'http://example.invalid:12345'):
                with self.assertRaises(ValueError):
                    env_fixture.pair(base, 'fixture')
            os.environ['UNUM_TEST_TRANSPORT'] = 'other'
            with self.assertRaises(ValueError):
                env_fixture.pair(BASE, 'fixture')
            api.assert_not_called()
            child.assert_not_called()

    def test_native_credential_pipe_and_shutdown(self):
        connected = dict(name=env_fixture.NAME, state='connected', hostname='mock-envd')
        with patch.dict(os.environ, dict(NATIVE, UNRELATED='unused'), clear=True), \
                patch('http.client.HTTPConnection') as api, patch('subprocess.Popen') as spawn, \
                patch('atexit.register') as cleanup:
            api.return_value.getresponse.side_effect = [Mock(status=200, read=Mock(return_value=json.dumps(r)))
                                                        for r in ([], {'pairing_token': 'fixture-only'}, [connected])]
            child = spawn.return_value
            child.poll.return_value = None
            self.assertEqual(env_fixture.pair(BASE, 'account-only'), env_fixture.NAME)
            self.assertEqual(spawn.call_count, 1)
            self.assertEqual(spawn.call_args.args[0][-1], '--serve')
            self.assertNotIn('fixture-only', str(spawn.call_args))
            self.assertNotIn('account-only', str(spawn.call_args))
            self.assertNotIn('UNRELATED', spawn.call_args.kwargs['env'])
            child.stdin.write.assert_called_once_with(b'"fixture-only"\n')
            cleanup.assert_called_once_with(env_fixture._stop, child)
            env_fixture._stop(child)
            child.stdin.close.assert_called_once()
            child.wait.assert_called_once()
