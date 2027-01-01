#!/bin/sh
# Test image only. The parent accepts stdio frames, never a deployment DSN.
set -eu
umask 077
work=$(mktemp -d /tmp/unum-workspace-XXXXXXXX)
mkdir "$work/s"
initdb -D "$work/data" --locale=C -E UTF8 --auth-local=peer --auth-host=reject >/dev/null
printf 'fixture postgres unum_test\nfixture postgres unum\n' >> "$work/data/pg_ident.conf"
printf 'local all postgres peer\nlocal all unum_test,unum peer map=fixture\n' > "$work/data/pg_hba.conf"
pg_ctl -D "$work/data" -w -l "$work/postgres.log" -o "-h '' -k $work/s -c unix_socket_permissions=0700 -c jit=off" start >/dev/null
trap 'pg_ctl -D "$work/data" -m fast -w stop >/dev/null' EXIT
psql -Xwq -h "$work/s" -v ON_ERROR_STOP=1 -d postgres -c 'CREATE ROLE unum LOGIN NOCREATEDB NOCREATEROLE NOSUPERUSER' -c 'CREATE ROLE unum_test LOGIN CREATEDB NOCREATEROLE NOSUPERUSER' -c 'GRANT unum TO unum_test' -c 'CREATE DATABASE unum_test OWNER unum_test'
psql -Xwq -h "$work/s" -v ON_ERROR_STOP=1 -d unum_test -c 'CREATE TABLE public.unum_disposable(id boolean)'
export UNUM_TEST_CLUSTER_URL="postgres://unum_test@localhost:5432/unum_test?host=$work/s&sslmode=disable"
export RUST_MIN_STACK=16777216
/usr/local/bin/module_check "$work/vault"
