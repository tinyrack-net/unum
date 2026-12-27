import contextlib
import io
import multiprocessing
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import verify_lock as locks

# A spawned interpreter can start slowly while builds share the machine. It is
# a hang guard, not a measurement; the locks under test keep short timeouts.
_SPAWN = 60


def _holder(tree, resource, pipe):
    os.chdir(tree)
    lock = locks.file_lock(resource) if isinstance(resource, Path) else locks.lease(resource)
    with lock as wait:
        pipe.send(wait)
        pipe.recv()


class LeaseSupport(unittest.TestCase):
    def test_invalid_resource(self):
        with self.assertRaises(ValueError):
            with locks.lease('../other'):
                self.fail('invalid resource')


class Lease(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.trees = [self.tmp / name for name in ('a', 'b', 'c')]
        for tree in self.trees:
            tree.mkdir()
        self.enterContext(patch.multiple(locks, _TIMEOUT=0.2,
                                         _REPORT=0.05, _POLL=0.01))
        self.enterContext(contextlib.chdir(self.trees[0]))

    def hold(self, index, resource):
        # Spawn so no lock descriptors from the parent are inherited.
        ctx = multiprocessing.get_context('spawn')
        parent, child = ctx.Pipe()
        proc = ctx.Process(target=_holder, args=(self.trees[index], resource, child))
        proc.start()
        child.close()

        def cleanup():
            if proc.is_alive():
                try:
                    parent.send(None)
                except OSError:
                    pass
                proc.join(_SPAWN)
                if proc.is_alive():
                    proc.kill()
                    proc.join(_SPAWN)
            parent.close()
            proc.close()

        self.addCleanup(cleanup)
        self.assertTrue(parent.poll(_SPAWN), 'holder did not acquire lease')
        self.assertIsInstance(parent.recv(), float)
        return proc

    def test_worktree_serialization_and_interruption(self):
        holder = self.hold(0, 'flutter')
        log = io.StringIO()
        with contextlib.redirect_stderr(log), self.assertRaisesRegex(TimeoutError, 'worktree'):
            with locks.lease('flutter'):
                self.fail('duplicate worktree lease')
        self.assertIn('Waiting', log.getvalue())
        self.assertIn('flutter', log.getvalue())
        with locks.lease('rust'):
            holder.kill()
            holder.join(_SPAWN)
            self.assertIsNotNone(holder.exitcode)
            self.assertNotEqual(holder.exitcode, 0)
            with locks.lease('flutter') as wait:
                self.assertGreaterEqual(wait, 0.0)

    def test_independent_worktrees_run_concurrently(self):
        self.hold(1, 'rust')
        self.hold(2, 'rust')
        with locks.lease('rust') as wait, locks.lease('flutter'):
            self.assertIsInstance(wait, float)

    def test_interrupt_releases_lock(self):
        with self.assertRaises(KeyboardInterrupt):
            with locks.lease('rust'):
                raise KeyboardInterrupt
        with locks.lease('rust') as wait:
            self.assertIsInstance(wait, float)

    def test_capture_file_exclusion_and_release(self):
        path = Path('app/build/capture.lock')
        path.parent.mkdir(parents=True)
        path.write_bytes(b'existing')
        holder = self.hold(0, path)
        with self.assertRaises(TimeoutError), locks.file_lock(path.absolute(), timeout=0.02):
            self.fail('duplicate capture lock')
        with locks.file_lock(path.with_name('other.lock'), timeout=0) as wait:
            self.assertIsInstance(wait, float)
        holder.kill()
        holder.join(_SPAWN)
        with locks.file_lock(path, timeout=1) as wait:
            self.assertGreaterEqual(wait, 0.0)
        self.assertEqual(path.read_bytes(), b'existing')

    @unittest.skipUnless(os.name == 'posix', 'legacy capture uses flock')
    def test_capture_compatible_with_flock(self):
        import fcntl

        path = Path('app/build/capture.lock')
        with locks.file_lock(path), path.open() as other:
            with self.assertRaises(BlockingIOError):
                fcntl.flock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def test_hard_link_rejected(self):
        path = Path('capture.lock')
        target = Path('target')
        target.write_bytes(b'unchanged')
        path.hardlink_to(target)
        with self.assertRaises(PermissionError), locks.file_lock(path):
            self.fail('locked a hard link')
        self.assertEqual(target.read_bytes(), b'unchanged')

    @unittest.skipUnless(os.name == 'posix', 'POSIX permissions and symlinks')
    def test_private_files_and_unsafe_paths(self):
        with locks.lease('rust'):
            pass
        directory = Path('out/worktree-locks')
        self.assertEqual(directory.stat().st_mode & 0o777, 0o700)
        for path in directory.iterdir():
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        directory.chmod(0o755)
        with self.assertRaises(PermissionError), locks.lease('rust'):
            self.fail('unsafe directory')
        directory.chmod(0o700)
        path = next(directory.iterdir())
        path.chmod(0o644)
        with self.assertRaises(PermissionError), locks.lease('rust'):
            self.fail('unsafe file')
        path.unlink()
        path.symlink_to(self.tmp / 'missing')
        with self.assertRaises(OSError), locks.lease('rust'):
            self.fail('followed symlink')
        self.assertFalse((self.tmp / 'missing').exists())
