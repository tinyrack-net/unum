#!/usr/bin/env python3
"""Run a trusted test against a fresh socket-only PostgreSQL 18.7 cluster.

python3 fixture.py --root /path/to/root/usr -- command [args ...]
The cluster is stopped but retained, including its log, under /tmp.
"""

import argparse
import secrets
import os
from pathlib import Path
import pwd
import resource
import socket
import struct
import subprocess
import sys
import tempfile

PORT = 54891  # Each run has a private socket directory; no TCP listener.
ROLES = tuple(f"p_{team}_{mode}" for team in "abcdefgh" for mode in ("read", "write", "migrate"))
ADMIN = "fixture_admin"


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


def bootstrap(directory, auth=None):
    execute(directory, "postgres", "CREATE DATABASE lab")
    roles = ", ".join(ROLES)
    statements = [
        "CREATE ROLE core LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE",
        *(f"CREATE ROLE {role} LOGIN NOSUPERUSER NOINHERIT NOCREATEDB NOCREATEROLE"
          for role in ROLES),
        "REVOKE ALL ON DATABASE lab FROM PUBLIC",
        "REVOKE ALL ON SCHEMA public FROM PUBLIC",
        "ALTER SCHEMA public OWNER TO core",
        f"GRANT CONNECT ON DATABASE lab TO core, {roles}",
        "GRANT CREATE, TEMP ON DATABASE lab TO core",
        f"GRANT {roles} TO core WITH ADMIN FALSE, INHERIT FALSE, SET TRUE",

    ]
    execute(directory, "lab", ";\n".join(statements))
    broker = Path(__file__).resolve().parents[2] / 'crates/core/src/runtime/pg_store/broker.sql'
    execute(directory, 'lab', broker.read_text(encoding='utf-8'))
    if auth:
        try:
            execute(directory, 'lab', f"SET log_min_error_statement=panic; SET log_statement='none'; ALTER ROLE core PASSWORD '{auth}'")
        except Exception:
            raise RuntimeError('fixture authentication bootstrap failed') from None
    execute(directory, 'lab', f'ALTER ROLE {ADMIN} NOLOGIN')


def tls_material(base):
    def openssl(*args):
        subprocess.run(['/usr/bin/openssl',*args],cwd=base,check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    for name in ('ca','other'):
        openssl('req','-x509','-newkey','rsa:2048','-nodes','-days','1','-subj',f'/CN={name}', '-keyout',name+'.key','-out',name+'.pem')
    openssl('req','-newkey','rsa:2048','-nodes','-subj','/CN=lab.invalid','-keyout','server.key','-out','server.csr')
    (base/'server.key').chmod(0o600)
    (base/'ext').write_text('subjectAltName=DNS:lab.invalid\nextendedKeyUsage=serverAuth\n')
    openssl('x509','-req','-days','1','-in','server.csr','-CA','ca.pem','-CAkey','ca.key','-CAcreateserial','-extfile','ext','-out','server.pem')


def main():
    global PORT
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True)
    restart = parser.add_mutually_exclusive_group()
    restart.add_argument("--restart-retirement", action="store_true")
    restart.add_argument("--restart-radar", action="store_true")
    restart.add_argument("--tls", action="store_true")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if len(args.command) < 2 or args.command[0] != "--":
        parser.error("expected -- command [args ...]")

    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    root = args.root.resolve(strict=True)
    binaries = root / "lib/postgresql/18/bin"
    user = pwd.getpwuid(os.geteuid()).pw_name.replace('"', '""')
    base = Path(tempfile.mkdtemp(prefix="unum-pg-", dir="/tmp"))
    print(f"Retaining PostgreSQL fixture: {base}", file=sys.stderr, flush=True)
    auth = None
    if args.tls:
        if 'native_tls_scram' not in args.command:
            parser.error('expected native_tls_scram')
        with socket.socket() as sock:
            sock.bind(('127.0.0.1',0))
            PORT=sock.getsockname()[1]
        tls_material(base)
        auth=secrets.token_hex(32)
    directory = base / "s"
    directory.mkdir(mode=0o700)
    data = base / "pg"
    env = dict(PATH="/usr/bin:/bin", HOME=str(base), LANG="C.UTF-8",
               LD_LIBRARY_PATH=str(root / "lib/x86_64-linux-gnu"))
    version = subprocess.check_output([binaries / "postgres", "--version"], env=env, text=True)
    if not version.split()[2].startswith("18."):
        parser.error(f"expected PostgreSQL 18, got {version.strip()}")

    def pg(tool, *options):
        subprocess.run([binaries / tool, "-D", data, *options], env=env,
                       check=True, stdout=subprocess.DEVNULL)

    pg("initdb", "-U", ADMIN, "--auth-local=peer", "--auth-host=reject",
       "--locale=C", "-E", "UTF8", "-L", root / "share/postgresql/18")
    (data / "pg_hba.conf").write_text(
        f"local postgres,lab {ADMIN} peer map=fixture\n"
        "local lab /^uc_[0-9a-f]{32}_[rwm]$ peer map=fixture\n"
        f"local lab core,{','.join(ROLES)} peer map=fixture\n"
    )
    (data / "pg_ident.conf").write_text(f'fixture "{user}" /^uc_[0-9a-f]{{32}}_[rwm]$\n' + "".join(
        f'fixture "{user}" {role}\n' for role in (ADMIN, "core", *ROLES)
    ))
    with (data / "postgresql.conf").open("a") as config:
        config.write(f"\nlisten_addresses=''\nunix_socket_directories='{directory}'\n"
                     f"unix_socket_permissions=0700\nport={PORT}\njit=off\n")
    if auth:
        with (data/'pg_hba.conf').open('a') as hba:
            hba.write('hostssl lab core,/^uc_[0-9a-f]{32}_[rwm]$ 127.0.0.1/32 scram-sha-256\n')
        with (data/'postgresql.conf').open('a') as config:
            config.write(f"listen_addresses='127.0.0.1'\nssl=on\nssl_cert_file='{base}/server.pem'\nssl_key_file='{base}/server.key'\n")
    try:
        pg("pg_ctl", "-w", "-l", base / "pg.log", "start")
        bootstrap(directory,auth)
        child = {k: v for k, v in os.environ.items() if not k.startswith(("PG", "UNUM_TEST_PG_"))}
        child.update(
            UNUM_TEST_PG_SOCKET=str(directory),
            UNUM_TEST_PG_PORT=str(PORT),
            UNUM_TEST_PG_DATABASE="lab",
            UNUM_TEST_PG_CORE=f"postgres://core@localhost:{PORT}/lab?host={directory}&sslmode=disable",
        )
        if args.restart_retirement or args.restart_radar:
            test, key = (('retired_store_is_fenced_and_preserved', 'RETIREMENT') if args.restart_retirement else
                         ('native_radar_roundtrip', 'RADAR'))
            if test not in args.command:
                parser.error(f'restart requires {test}')
            step = f'UNUM_TEST_{key}_STEP'
            child[step] = "before"
            subprocess.run(args.command[1:], env=child, check=True)
            pg("pg_ctl", "-m", "fast", "-w", "stop")
            if (data / "postmaster.pid").exists() or (directory / f".s.PGSQL.{PORT}").exists():
                raise RuntimeError("fixture not stopped")
            pg("pg_ctl", "-w", "-l", base / "pg.log", "start")
            print(f"PostgreSQL restarted; checking persisted {key}", flush=True)
            child[step] = "after"
        if auth:
            child.update(UNUM_LAB_TLS_DIR=str(base))
        status = subprocess.run(args.command[1:], env=child,input=(auth+'\n').encode() if auth else None).returncode
        return status if status >= 0 else 128 - status
    finally:
        pid = data / "postmaster.pid"
        if pid.exists():
            pg("pg_ctl", "-m", "fast", "-w", "stop")
        if pid.exists() or (directory / f".s.PGSQL.{PORT}").exists():
            raise RuntimeError(f"Could not confirm shutdown: {base}")
        print("PostgreSQL stopped", file=sys.stderr)


if __name__ == "__main__":
    sys.exit(main())
