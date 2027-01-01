"""Linux PG18 peer-only fixtures. The application is an ordinary database owner."""
from contextlib import contextmanager
import os
import pwd
import socket
import struct
import subprocess

PORT = 54891
ADMIN = 'fixture_admin'


def u32(value):
    return struct.pack("!I", value)


def execute(directory, database, sql, role=ADMIN):
    """Peer-only simple query protocol: the server bundle does not include psql."""
    with socket.socket(socket.AF_UNIX) as conn:
        conn.settimeout(10)
        conn.connect(str(directory / f".s.PGSQL.{PORT}"))
        startup = u32(196608) + f"user\0{role}\0database\0{database}\0\0".encode()
        query = sql.encode() + b"\0"
        with conn.makefile("rb") as stream:
            for tag, body in ((b"", startup), (b"Q", query)):
                conn.sendall(tag + u32(len(body) + 4) + body)
                while True:
                    header = stream.read(5)
                    if len(header) != 5:
                        raise ConnectionError("PostgreSQL closed the connection")
                    kind, size = struct.unpack("!cI", header)
                    if not 4 <= size <= 1 << 20:
                        raise ValueError("Invalid PostgreSQL message length")
                    payload = stream.read(size - 4)
                    if len(payload) != size - 4:
                        raise ConnectionError("Incomplete PostgreSQL message")
                    if kind == b"E":
                        raise RuntimeError(payload.decode(errors="replace"))
                    if kind == b"Z":
                        break
            conn.sendall(b"X" + u32(4))


def database_url(directory):
    return f'postgres://unum@localhost:{PORT}/unum?host={directory}&sslmode=disable'


def bootstrap(directory, workspace):
    execute(directory, 'postgres', 'CREATE ROLE unum LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE')
    if workspace:
        # Only the harness can allocate empty databases on behalf of the application.
        execute(directory, 'postgres', 'CREATE ROLE unum_test LOGIN CREATEDB NOSUPERUSER NOCREATEROLE; '
                'GRANT unum TO unum_test')
        execute(directory, 'postgres', 'CREATE DATABASE unum_test OWNER unum_test')
        execute(directory, 'unum_test', 'CREATE TABLE public.unum_disposable(id boolean)')
    else:
        execute(directory, 'postgres', 'CREATE DATABASE unum OWNER unum')
    execute(directory, 'postgres', f'ALTER ROLE {ADMIN} NOLOGIN')


@contextmanager
def cluster(base, root, env, *, store=None):
    binaries = root / 'lib/postgresql/18/bin'
    pg_env = dict(env, LD_LIBRARY_PATH=str(root / 'lib/x86_64-linux-gnu'))
    version = subprocess.check_output([binaries / 'postgres', '--version'], env=pg_env, text=True)
    if not version.split()[2].startswith('18.'):
        raise RuntimeError('PostgreSQL 18 required')
    workspace = store is not None
    data = (store or base) / 'pg'
    directory = base / 's'
    directory.mkdir(mode=0o700)

    def pg(tool, *args):
        subprocess.run([binaries / tool, '-D', data, *args], env=pg_env, cwd=base,
                       check=True, stdout=subprocess.DEVNULL)

    pg('initdb', '-U', ADMIN, '--auth-local=peer', '--auth-host=reject',
       '--locale=C', '-E', 'UTF8', '-L', root / 'share/postgresql/18')
    user = pwd.getpwuid(os.geteuid()).pw_name.replace('"', '""')
    roles = [ADMIN, 'unum'] + (['unum_test'] if workspace else [])
    (data / 'pg_ident.conf').write_text(''.join(
        f'fixture "{user}" {role}\n' for role in roles))
    (data / 'pg_hba.conf').write_text(f"local all {','.join(roles)} peer map=fixture\n")
    with (data / 'postgresql.conf').open('a') as config:
        config.write(f"\nlisten_addresses=''\nunix_socket_directories='{directory}'\n"
                     f'unix_socket_permissions=0700\nport={PORT}\njit=off\nmax_connections=180\n'
                     'log_min_error_statement=panic\nlog_parameter_max_length_on_error=0\n')
    pid = data / 'postmaster.pid'
    try:
        pg('pg_ctl', '-w', '-l', base / 'pg.log', 'start')
        bootstrap(directory, workspace)
        print(f'PG {version.split()[2]}: peer-only, ordinary owner, DBA login disabled', flush=True)
        yield directory
    finally:
        if pid.exists():
            pg('pg_ctl', '-m', 'fast', '-w', '-t', '600', 'stop')
        if pid.exists() or (directory / f'.s.PGSQL.{PORT}').exists():
            raise RuntimeError('PostgreSQL shutdown not confirmed')
        print('PostgreSQL stopped', flush=True)
