#!/usr/bin/env python3
"""Start a fresh test-only PostgreSQL cluster, run one suite, then stop it."""
import argparse, os, pwd, subprocess, sys, tempfile, resource
from pathlib import Path
from fixture import ADMIN, PORT, execute


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, required=True, help='PostgreSQL 18 usr tree')
    parser.add_argument('command', nargs=argparse.REMAINDER)
    args=parser.parse_args()
    if len(args.command)<2 or args.command[0]!='--':parser.error('expected -- command')
    original_mask=os.umask(0o077)
    resource.setrlimit(resource.RLIMIT_CORE,(0,0))
    base=Path(tempfile.mkdtemp(prefix='unum-workspace-',dir='/tmp'))
    print('Private workspace:',base,flush=True)
    root=args.root.resolve(strict=True)
    parent=Path(os.environ.get('UNUM_TEST_DATA_PARENT',str(Path.cwd()/'target'))).resolve()
    parent.mkdir(parents=True,exist_ok=True)
    store=Path(tempfile.mkdtemp(prefix='unum-pg-suite-',dir=parent))
    print('Retaining data:',store,flush=True)
    data=store/'pg';directory=base/'s';directory.mkdir()
    env=dict(HOME=str(base),LANG='C.UTF-8',PATH='/usr/bin:/bin',LD_LIBRARY_PATH=str(root/'lib/x86_64-linux-gnu'))
    def pg(tool,*argv):
        subprocess.run([root/'lib/postgresql/18/bin'/tool,'-D',data,*argv],cwd=base,env=env,check=True,stdout=subprocess.DEVNULL)
    pg('initdb','-U',ADMIN,'--auth-local=peer','--auth-host=reject','--locale=C','-E','UTF8','-L',root/'share/postgresql/18')
    user=pwd.getpwuid(os.geteuid()).pw_name.replace('"','""')
    (data/'pg_hba.conf').write_text(f'local all {ADMIN},unum_test peer map=lab\n')
    (data/'pg_ident.conf').write_text(''.join(f'lab "{user}" {role}\n' for role in [ADMIN,'unum_test']))
    with (data/'postgresql.conf').open('a') as conf:
        conf.write(f"\nlisten_addresses=''\nunix_socket_directories='{directory}'\nunix_socket_permissions=0700\nport={PORT}\njit=off\nmax_connections=180\nlog_min_error_statement=panic\nlog_parameter_max_length_on_error=0\n")
    try:
        pg('pg_ctl','-w','-l',base/'pg.log','start')
        execute(directory,'postgres','CREATE ROLE unum_test LOGIN CREATEDB NOSUPERUSER NOCREATEROLE')
        execute(directory,'postgres','CREATE DATABASE unum_test OWNER unum_test')
        execute(directory,'unum_test',f'CREATE TABLE public.unum_disposable(id boolean); ALTER ROLE {ADMIN} NOLOGIN')
        child={k:v for k,v in os.environ.items() if not k.startswith(('PG','UNUM_TEST_')) and not k.endswith(('_DATABASE_URL','_TEST_DB')) and k!='DATABASE_URL'}
        child.update(UNUM_TEST_PG_ROOT=str(root),UNUM_TEST_CLUSTER_URL=f'postgres://unum_test@localhost:{PORT}/unum_test?host={directory}&sslmode=disable',RUST_TEST_THREADS='4',RUST_MIN_STACK='16777216')
        return subprocess.run(args.command[1:],env=child,umask=original_mask).returncode
    finally:
        if (data/'postmaster.pid').exists():pg('pg_ctl','-m','fast','-w','-t','600','stop')
        if (data/'postmaster.pid').exists() or (directory/f'.s.PGSQL.{PORT}').exists():raise RuntimeError('shutdown unconfirmed')
        print('Test PostgreSQL stopped',flush=True)
if __name__=='__main__':sys.exit(main())
