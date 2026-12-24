import contextlib
import io
import os
from pathlib import Path
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch

import integration_clean as clean


RUN = '0123456789abcdef'


class IntegrationClean(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch('integration.pin_engine'))
        tmp = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(contextlib.chdir(tmp))
        self.enterContext(patch.dict(os.environ, KEEP='', COMPOSE_PROJECT_NAME='other'))
        self.docker = self.enterContext(patch.object(subprocess, 'run'))
        self.docker.return_value.returncode = 0
        self.enterContext(contextlib.redirect_stderr(io.StringIO()))
        self.output = self.enterContext(contextlib.redirect_stdout(io.StringIO()))
        self.wt = clean.integration.worktree_id()
        self.root = Path('out/runs') / RUN
        self.root.mkdir(parents=True)
        self.owner = self.root / 'owner'
        self.owner.write_text(self.wt + '\n')
        self.active = self.root / 'active'
        self.active.touch()
        self.stack = f'unum-{self.wt}-{RUN}-1'
        self.record = self.root / 'ui-mcp-1.stack'
        self.record.write_bytes(f'{self.stack} 10.241.254\r\n'.encode())

    def run_one(self):
        return clean.main(['--run', RUN])

    def test_exact_resources_and_logs(self):
        log = self.root / 'suite.log'
        log.write_bytes(b'preserved')
        self.assertEqual(self.run_one(), 0)
        server = f'unum-server:verify-{self.wt}-{RUN}'
        browser = f'unum-browser:verify-{self.wt}-{RUN}'
        fixture = f'unum-test-envd:verify-{self.wt}-{RUN}'
        module = f'unum-test-module:verify-{self.wt}-{RUN}'
        calls = self.docker.call_args_list
        empty = calls[2].kwargs['env']['ENV_FILE']
        self.assertEqual(Path(empty).name, 'empty.env')
        self.assertEqual([c.args[0] for c in calls], [
            ['docker', 'rm', '-f', self.stack + '-envd'],
            ['docker', 'rm', '-f', self.stack + '-module'],
            ['docker', 'compose', '-p', self.stack, '--env-file', empty,
             '-f', 'deploy/compose.yaml', '-f', 'deploy/compose.test.yaml',
             'down', '--remove-orphans', '-v', '-t', '2'],
            ['docker', 'image', 'inspect', server], ['docker', 'image', 'rm', server],
            ['docker', 'image', 'inspect', browser], ['docker', 'image', 'rm', browser],
            ['docker', 'image', 'inspect', fixture], ['docker', 'image', 'rm', fixture],
            ['docker', 'image', 'inspect', module], ['docker', 'image', 'rm', module],
        ])
        env = calls[2].kwargs['env']
        self.assertEqual(env['NET'], '10.241.254')
        self.assertEqual(env['STACK'], self.stack)
        self.assertTrue(Path(empty).is_absolute())
        self.assertNotIn('COMPOSE_PROJECT_NAME', env)
        self.assertEqual(log.read_bytes(), b'preserved')
        self.assertTrue(self.record.exists())

    def test_killed_parent_cannot_authorize_cleanup(self):
        (self.root / 'incomplete').touch()
        self.assertEqual(self.run_one(), 1)
        self.docker.assert_not_called()

    def test_keep(self):
        with patch.dict(os.environ, KEEP='1'):
            self.assertEqual(self.run_one(), 0)
        self.docker.assert_not_called()

    def test_wrong_owner_or_missing_lock(self):
        self.owner.write_text('other')
        self.assertEqual(self.run_one(), 0)
        self.owner.write_text(self.wt)
        self.active.rename(self.root / 'not-active')
        self.assertEqual(self.run_one(), 0)
        self.assertFalse(self.active.exists())
        self.docker.assert_not_called()

    def test_busy(self):
        with patch.object(clean.verify_lock, 'file_lock', side_effect=TimeoutError) as lock:
            self.assertEqual(self.run_one(), 0)
        lock.assert_called_once_with(self.active.absolute(), timeout=0)
        self.assertIn('Active: ' + RUN, self.output.getvalue())
        self.docker.assert_not_called()

    def test_lock_covers_docker(self):
        held = False

        @contextlib.contextmanager
        def lock(path, timeout):
            nonlocal held
            held = True
            yield
            held = False

        def docker(*args, **kwargs):
            self.assertTrue(held)
            return subprocess.CompletedProcess(args, 1)

        self.docker.side_effect = docker
        with patch.object(clean.verify_lock, 'file_lock', lock):
            self.assertEqual(self.run_one(), 0)
        self.assertFalse(held)
        self.assertEqual(self.docker.call_count, 7)  # missing images aren't removed

    def test_stale_only(self):
        self.assertEqual(clean.main(['--stale']), 0)
        self.docker.assert_not_called()
        old = time.time() - 86401
        os.utime(self.root, (old, old))
        self.assertEqual(clean.main(['--stale']), 0)
        self.assertEqual(self.docker.call_count, 11)

    def test_bad_arguments(self):
        for args in ([], ['--run', '../' + RUN], ['--run', RUN.upper()],
                     ['--run', RUN, '--stale'], ['--run', RUN + '0']):
            with self.subTest(args=args), self.assertRaises(SystemExit) as exc:
                clean.main(args)
            self.assertEqual(exc.exception.code, 2)
        self.docker.assert_not_called()

    def test_validate_all_before_docker(self):
        for record in ('x' * 257, 'other-1 10.241.1', self.stack + ' 10.241.255',
                       self.stack + ' 10.241.0', self.stack + ' 10.241.1\nextra',
                       self.stack + 'x 10.241.1', self.stack + ' 10.240.1'):
            with self.subTest(record=record):
                (self.root / 'z.stack').write_text(record)
                self.assertEqual(self.run_one(), 1)
                self.docker.assert_not_called()

    def test_links(self):
        for path in (self.owner, self.record, self.active, self.root, self.root.parent, Path('out')):
            with self.subTest(path=path):
                target = path.rename(path.with_name('saved'))
                try:
                    path.symlink_to(target.absolute(), target_is_directory=target.is_dir())
                except OSError as exc:
                    self.skipTest(str(exc))
                self.assertEqual(self.run_one(), 1)
                self.docker.assert_not_called()
                path.unlink()
                target.rename(path)

    @unittest.skipIf(os.name == 'nt', 'POSIX ownership')
    def test_foreign_uid(self):
        with patch.object(os, 'geteuid', return_value=os.geteuid() + 1):
            self.assertEqual(self.run_one(), 1)
        self.docker.assert_not_called()

    def test_compose_failure_stops_image_removal(self):
        self.docker.side_effect = [None, None, subprocess.CalledProcessError(1, 'compose')]
        self.assertEqual(self.run_one(), 1)
        self.assertEqual(self.docker.call_count, 3)


if __name__ == '__main__':
    unittest.main()
