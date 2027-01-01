-- Registry and transactional commit functions. The DBA role broker is installed separately.
CREATE SCHEMA unum_api;
REVOKE ALL ON SCHEMA unum_api FROM PUBLIC;
CREATE TABLE public.unum_capsule_stores(
 store_id text PRIMARY KEY, owner_id text NOT NULL, capsule text NOT NULL,
 epoch text NOT NULL, account_scope text NOT NULL, namespace text NOT NULL UNIQUE,
 reader text NOT NULL UNIQUE, writer text NOT NULL UNIQUE, migrator text NOT NULL UNIQUE,
 state text NOT NULL CHECK(state IN ('preparing','active','retired','quarantine','cleaning','removed')),
 CHECK (reader<>writer AND reader<>migrator AND writer<>migrator)
);
ALTER TABLE public.unum_capsule_stores ADD UNIQUE(owner_id,capsule,epoch,store_id);
ALTER TABLE public.capsule_projects ADD COLUMN active_pg_store_id text,
 ADD FOREIGN KEY(owner_id,id,epoch,active_pg_store_id) REFERENCES public.unum_capsule_stores(owner_id,capsule,epoch,store_id);
CREATE UNIQUE INDEX unum_active_store ON public.unum_capsule_stores(owner_id,capsule,epoch,account_scope) WHERE state='active';
REVOKE ALL ON TABLE public.unum_capsule_stores FROM PUBLIC;
-- Host registry is inaccessible to guest roles. Enforce a one-to-one identity
-- even when reader, writer and migration slots are compared across rows.
CREATE TABLE public.unum_role_reservations(role_name text PRIMARY KEY, store_id text NOT NULL REFERENCES public.unum_capsule_stores(store_id));
REVOKE ALL ON public.unum_role_reservations FROM PUBLIC;
CREATE FUNCTION unum_api.reserve_roles() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
 INSERT INTO public.unum_role_reservations VALUES(NEW.reader,NEW.store_id),(NEW.writer,NEW.store_id),(NEW.migrator,NEW.store_id);
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION unum_api.reserve_roles() FROM PUBLIC;
CREATE TRIGGER reserve_roles AFTER INSERT ON public.unum_capsule_stores FOR EACH ROW EXECUTE FUNCTION unum_api.reserve_roles();
-- Fence new logins in the same transaction as retirement.
-- Pre-assigned logins are never passed to the broker.
CREATE FUNCTION unum_api.fence_managed() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE prefix text;
BEGIN
 IF left(OLD.reader,3)='uc_' OR left(OLD.writer,3)='uc_' OR left(OLD.migrator,3)='uc_' THEN
  prefix:='uc_'||replace(OLD.store_id::uuid::text,'-','')||'_';
  IF (OLD.reader,OLD.writer,OLD.migrator) IS DISTINCT FROM (prefix||'r',prefix||'w',prefix||'m') THEN
   RAISE EXCEPTION 'unverified managed store' USING ERRCODE='42501';
  END IF;
  PERFORM unum_broker.fence(OLD.store_id::uuid);
 END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION unum_api.fence_managed() FROM PUBLIC;
CREATE TRIGGER fence_managed AFTER UPDATE OF state ON public.unum_capsule_stores FOR EACH ROW
 WHEN (OLD.state='active' AND NEW.state='retired') EXECUTE FUNCTION unum_api.fence_managed();
CREATE FUNCTION unum_api.retire_stores() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
 UPDATE public.unum_capsule_stores SET state='retired' WHERE owner_id=OLD.owner_id AND capsule=OLD.id AND epoch=OLD.epoch AND state='active';
 RETURN OLD;
END $$;
REVOKE ALL ON FUNCTION unum_api.retire_stores() FROM PUBLIC;
CREATE TRIGGER retire_stores AFTER DELETE ON public.capsule_projects FOR EACH ROW EXECUTE FUNCTION unum_api.retire_stores();
-- A source edit cannot silently detach an active PostgreSQL database, and SQL+KV
-- cannot be silently reset while the native store remains active.
CREATE FUNCTION unum_api.protect_binding() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
 IF NOT EXISTS(SELECT FROM public.unum_capsule_stores WHERE owner_id=OLD.owner_id AND capsule=OLD.id AND epoch=OLD.epoch AND state='active') THEN
  RETURN NEW;
 END IF;
 IF ((NEW.files::jsonb->>'capsule.json')::jsonb->'database' IS DISTINCT FROM 'true'::jsonb OR NEW.epoch<>OLD.epoch) THEN
  RAISE EXCEPTION 'native store binding cannot be detached' USING ERRCODE='40001';
 END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION unum_api.protect_binding() FROM PUBLIC;
CREATE TRIGGER protect_binding BEFORE UPDATE OF files,epoch ON public.capsule_projects FOR EACH ROW EXECUTE FUNCTION unum_api.protect_binding();
CREATE FUNCTION unum_api.finish(sid text, expected text, policy_version bigint, payload text)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE n bigint; binding public.unum_capsule_stores%ROWTYPE; actual_policy bigint;
BEGIN
 SELECT * INTO binding FROM public.unum_capsule_stores WHERE store_id=sid AND state='active'
 AND session_user::text IN (writer,migrator);
 IF NOT FOUND THEN RAISE EXCEPTION 'unavailable' USING ERRCODE='42501'; END IF;
 PERFORM 1 FROM public.capsule_projects WHERE owner_id=binding.owner_id AND id=binding.capsule AND epoch=binding.epoch AND active_pg_store_id=sid FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'scope changed' USING ERRCODE='40001'; END IF;
 PERFORM 1 FROM public.unum_capsule_stores WHERE store_id=sid AND state='active' AND session_user::text IN (writer,migrator) FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION 'unavailable' USING ERRCODE='42501'; END IF;
 IF jsonb_typeof(payload::jsonb)<>'object' OR octet_length(payload)>1048576 THEN RAISE EXCEPTION 'invalid state' USING ERRCODE='22023'; END IF;
 UPDATE public.capsule_projects SET storage=payload,generation=generation+1
 WHERE owner_id=binding.owner_id AND id=binding.capsule AND epoch=binding.epoch AND active_pg_store_id=sid
 AND epoch||':'||revision||':'||generation=expected RETURNING generation INTO n;
 IF NOT FOUND THEN RAISE EXCEPTION 'stale generation' USING ERRCODE='40001'; END IF;
 SELECT (value::jsonb->>'revision')::bigint INTO actual_policy FROM public.settings
 WHERE owner_id=binding.owner_id AND key='policy' FOR SHARE;
 IF NOT FOUND OR coalesce(actual_policy,0)<>policy_version THEN RAISE EXCEPTION 'changed policy' USING ERRCODE='40001'; END IF;
 RETURN n;
END $$;
REVOKE ALL ON FUNCTION unum_api.finish(text,text,bigint,text) FROM PUBLIC;
