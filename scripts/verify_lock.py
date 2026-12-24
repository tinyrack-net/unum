"""Process locks for local verification, called from the worktree root."""

import errno
import os
import stat
import sys
import time
from contextlib import contextmanager
from pathlib import Path

if os.name == 'nt':
    import msvcrt
else:
    import fcntl


_TIMEOUT = 1800.0
_REPORT = 30.0
_POLL = 0.1


def _check_path(path, directory=False):
    info = path.lstat()
    expected = stat.S_ISDIR if directory else stat.S_ISREG
    if not expected(info.st_mode) or (
        os.name == 'nt' and info.st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT
    ):
        raise PermissionError(f'Unsafe lock path: {path}')
    return info


def _try_lock(fd):
    try:
        if os.name == 'nt':
            # The descriptor stays at offset zero. Windows permits locking a
            # byte beyond EOF, so even an empty capture.lock needs no writes.
            msvcrt.locking(fd, msvcrt.LK_NBLCK, 1)
        else:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as exc:
        busy = errno.EACCES if os.name == 'nt' else errno.EWOULDBLOCK
        if exc.errno != busy:
            raise
        return False
    return True


@contextmanager
def file_lock(path, timeout=None):
    """Yield seconds waited for an exclusive lock; None waits indefinitely."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    _check_path(path.parent, directory=True)
    flags = os.O_RDWR | os.O_CREAT
    if os.name == 'nt':
        try:
            _check_path(path)
        except FileNotFoundError:
            pass
        flags |= os.O_BINARY
    else:
        flags |= os.O_NOFOLLOW | os.O_NONBLOCK

    # Never truncate or unlink: existing holders and waiters share one inode.
    start = time.monotonic()
    report = _REPORT
    fd = os.open(path, flags, 0o600)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or (
            os.name != 'nt' and info.st_uid != os.geteuid()
        ):
            raise PermissionError(f'Unsafe lock file: {path}')
        while not _try_lock(fd):
            elapsed = time.monotonic() - start
            if timeout is not None and elapsed >= timeout:
                raise TimeoutError(f'Timed out after {elapsed:.1f}s waiting for {path}')
            if elapsed >= report:
                print(f'Waiting {elapsed:.1f}s for {path}', file=sys.stderr, flush=True)
                report = elapsed + _REPORT
            time.sleep(_POLL if timeout is None else min(_POLL, timeout - elapsed))
        try:
            if not os.path.samestat(info, _check_path(path)):
                raise PermissionError(f'Lock file replaced: {path}')
            yield time.monotonic() - start
        finally:
            if os.name == 'nt':
                msvcrt.locking(fd, msvcrt.LK_UNLCK, 1)
            else:
                fcntl.flock(fd, fcntl.LOCK_UN)
    finally:
        os.close(fd)


@contextmanager
def lease(resource):
    """Serialize only commands sharing this worktree's build artifacts."""
    if resource not in ('flutter', 'rust'):
        raise ValueError(f'Unknown verification resource: {resource}')
    out = Path.cwd() / 'out'
    out.mkdir(exist_ok=True)
    _check_path(out, directory=True)
    directory = out / 'worktree-locks'
    directory.mkdir(mode=0o700, exist_ok=True)
    info = _check_path(directory, directory=True)
    if os.name != 'nt' and (
        info.st_uid != os.geteuid() or info.st_mode & 0o777 != 0o700
    ):
        raise PermissionError(f'Unsafe lock directory: {directory}')
    path = directory / f'{resource}.lock'
    with file_lock(path, timeout=_TIMEOUT) as wait:
        if os.name != 'nt' and stat.S_IMODE(path.stat().st_mode) != 0o600:
            raise PermissionError(f'Unsafe lock permissions: {path}')
        yield wait
