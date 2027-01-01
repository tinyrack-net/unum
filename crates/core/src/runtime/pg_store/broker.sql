-- DBA bootstrap, once on a dedicated PostgreSQL 18 deployment. Not a Core migration.
-- No stored credentials. Core must lack CREATE on the broker schema and SET on its owner.
BEGIN;
SET LOCAL search_path=pg_catalog,pg_temp;
DO $$ BEGIN
 IF current_setting('server_version_num')::integer < 180000 OR NOT EXISTS(
   SELECT FROM pg_roles WHERE rolname='core' AND rolcanlogin AND NOT (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)
 ) THEN RAISE EXCEPTION 'unsupported host or core role'; END IF;
END $$;
CREATE ROLE unum_role_admin NOLOGIN NOINHERIT CREATEROLE NOSUPERUSER NOCREATEDB NOREPLICATION NOBYPASSRLS;
CREATE SCHEMA unum_broker AUTHORIZATION unum_role_admin;
REVOKE ALL ON SCHEMA unum_broker FROM PUBLIC;
DO $$ BEGIN
 EXECUTE format('GRANT CONNECT ON DATABASE %I TO unum_role_admin WITH GRANT OPTION', current_database());
END $$;
SET LOCAL ROLE unum_role_admin;
SET LOCAL search_path=pg_catalog,pg_temp;
CREATE TABLE unum_broker.issued(sid uuid NOT NULL, slot text NOT NULL CHECK(slot IN ('r','w','m')),
 role_oid oid UNIQUE NOT NULL, fenced boolean NOT NULL DEFAULT false, PRIMARY KEY(sid,slot));
REVOKE ALL ON unum_broker.issued FROM PUBLIC,core;
CREATE FUNCTION unum_broker.issue(s uuid) RETURNS void LANGUAGE plpgsql SECURITY DEFINER STRICT
 SET search_path=pg_catalog,pg_temp SET createrole_self_grant='' AS $$
DECLARE k text; n text;
BEGIN
 IF session_user <> 'core' OR EXISTS(SELECT FROM unum_broker.issued WHERE sid=s) THEN
  RAISE EXCEPTION 'issuance denied' USING ERRCODE='42501';
 END IF;
 FOREACH k IN ARRAY ARRAY['r','w','m'] LOOP
  n:='uc_'||replace(s::text,'-','')||'_'||k;
  EXECUTE format('CREATE ROLE %I LOGIN NOINHERIT NOSUPERUSER NOCREATEROLE NOCREATEDB NOREPLICATION NOBYPASSRLS',n);
  EXECUTE format('GRANT CONNECT ON DATABASE %I TO %I',current_database(),n);
  EXECUTE format('GRANT %I TO core WITH ADMIN FALSE, INHERIT FALSE, SET TRUE',n);
  INSERT INTO unum_broker.issued(sid,slot,role_oid) VALUES(s,k,n::regrole::oid);
 END LOOP;
END $$;
-- Only fresh, server-named roles; no password rotation or arbitrary ALTER.
CREATE FUNCTION unum_broker.issue_scram(s uuid,r text,w text,m text) RETURNS void
 LANGUAGE plpgsql SECURITY DEFINER STRICT SET search_path=pg_catalog,pg_temp AS $$
DECLARE k text; v text;
BEGIN
 IF session_user <> 'core' OR r=w OR w=m OR m=r THEN RAISE EXCEPTION 'issuance denied' USING ERRCODE='42501'; END IF;
 PERFORM unum_broker.issue(s);
 FOR k,v IN VALUES ('r',r),('w',w),('m',m) LOOP
  IF v !~ '^SCRAM-SHA-256[$]4096:[A-Za-z0-9+/]{22}==[$][A-Za-z0-9+/]{43}=:[A-Za-z0-9+/]{43}=$' THEN
   RAISE EXCEPTION 'invalid verifier' USING ERRCODE='22023';
  END IF;
  EXECUTE format('ALTER ROLE %I PASSWORD %L','uc_'||replace(s::text,'-','')||'_'||k,v);
 END LOOP;
END $$;
REVOKE ALL ON FUNCTION unum_broker.issue_scram(uuid,text,text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION unum_broker.issue_scram(uuid,text,text,text) TO core;
CREATE FUNCTION unum_broker.fence(s uuid) RETURNS void LANGUAGE plpgsql SECURITY DEFINER STRICT
 SET search_path=pg_catalog,pg_temp AS $$
DECLARE rec record; n text; amount integer:=0;
BEGIN
 IF session_user <> 'core' THEN RAISE EXCEPTION 'denied' USING ERRCODE='42501'; END IF;
 FOR rec IN SELECT * FROM unum_broker.issued WHERE sid=s ORDER BY slot FOR UPDATE LOOP
  n:='uc_'||replace(s::text,'-','')||'_'||rec.slot;
  IF NOT EXISTS(SELECT FROM pg_roles WHERE oid=rec.role_oid AND rolname=n AND NOT (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)) THEN
   RAISE EXCEPTION 'identity changed' USING ERRCODE='42501';
  END IF;
  IF rec.fenced THEN
   IF EXISTS(SELECT FROM pg_roles WHERE oid=rec.role_oid AND rolcanlogin) THEN RAISE EXCEPTION 'unexpected login'; END IF;
   amount:=amount+1; CONTINUE;
  END IF;
  EXECUTE format('ALTER ROLE %I NOLOGIN',n);
  EXECUTE format('REVOKE CONNECT ON DATABASE %I FROM %I',current_database(),n);
  IF NOT EXISTS(SELECT FROM pg_roles WHERE oid=rec.role_oid AND rolname=n AND NOT rolcanlogin) THEN RAISE EXCEPTION 'role changed'; END IF;
  amount:=amount+1;
 END LOOP;
 IF amount<>3 THEN RAISE EXCEPTION 'not issued' USING ERRCODE='42501'; END IF;
 UPDATE unum_broker.issued SET fenced=true WHERE sid=s AND NOT fenced;
END $$;
REVOKE ALL ON FUNCTION unum_broker.issue(uuid),unum_broker.fence(uuid) FROM PUBLIC;
GRANT USAGE ON SCHEMA unum_broker TO core;
GRANT EXECUTE ON FUNCTION unum_broker.issue(uuid),unum_broker.fence(uuid) TO core;
COMMIT;
