//! Offline only. Stop guest launchers and exclude concurrent DBA changes first.
//! Registry rows and role reservations are permanent tombstones. No purge path:
//! any later disposal needs separate approval, identity/dependency review and a
//! DBA to fence logins, drain sessions and resolve prepared transactions.
use super::{Config, valid_ident};
use anyhow::{Context, Result, ensure};
use sqlx::{AnyConnection, AssertSqlSafe, Row};
use uuid::Uuid;

// A role reservation alone is not evidence that the catalog still matches.
// Check the migration ledger and all relations, including sequences and indexes,
// before switching to the only role allowed to own guest objects.
const VERIFIED: &str = "
SELECT EXISTS (
 SELECT FROM public.unum_capsule_stores s
 JOIN pg_namespace n ON n.nspname::text=s.namespace AND n.nspowner='core'::regrole
 JOIN pg_roles m ON m.rolname::text=s.migrator
 JOIN pg_class ledger ON ledger.relnamespace=n.oid AND ledger.relname='unum_migrations'
                      AND ledger.relkind='r' AND ledger.relowner=m.oid
 WHERE s.store_id=$1 AND s.account_scope ~ '^[0-9a-f]{64}$'
 AND (SELECT count(*) FROM public.unum_role_reservations WHERE store_id=s.store_id)=3
 AND (SELECT count(*) FROM public.unum_role_reservations v
      JOIN pg_roles r ON r.rolname::text=v.role_name
      WHERE v.store_id=s.store_id AND v.role_name IN (s.reader,s.writer,s.migrator)
      AND NOT (r.rolsuper OR r.rolinherit OR r.rolcreaterole OR r.rolcreatedb
               OR r.rolreplication OR r.rolbypassrls)
      AND NOT EXISTS (SELECT FROM pg_auth_members a WHERE a.member=r.oid)
      AND EXISTS (SELECT FROM pg_auth_members a WHERE a.roleid=r.oid
                  AND a.member='core'::regrole AND a.set_option)
      AND NOT EXISTS (SELECT FROM pg_auth_members a WHERE a.roleid=r.oid
                  AND (a.member<>'core'::regrole OR a.inherit_option OR a.admin_option)
                  AND NOT ($2 AND a.admin_option AND NOT a.set_option AND NOT a.inherit_option
                           AND a.member=to_regrole('unum_role_admin')))
      AND NOT EXISTS (SELECT FROM public.unum_capsule_stores x WHERE x.store_id<>s.store_id
                      AND v.role_name IN (x.reader,x.writer,x.migrator)))=3
 AND NOT EXISTS (SELECT FROM pg_class c WHERE c.relnamespace=n.oid
                  AND (c.relowner<>m.oid OR c.relkind NOT IN ('r','i','S')))
 AND (s.state<>'retired' OR has_schema_privilege(m.oid,n.oid,'USAGE'))
 AND NOT EXISTS (SELECT FROM pg_proc WHERE pronamespace=n.oid)
 AND NOT EXISTS (SELECT FROM pg_class c JOIN pg_attribute a ON a.attrelid=c.oid
                 WHERE c.relnamespace=n.oid AND a.attacl IS NOT NULL)
 AND NOT EXISTS (SELECT FROM aclexplode(n.nspacl) a WHERE a.grantee<>n.nspowner
                 AND NOT EXISTS (SELECT FROM pg_roles r WHERE r.oid=a.grantee
                                 AND r.rolname::text IN (s.reader,s.writer,s.migrator)))
)";

// A second transaction observes sessions after the namespace fence is visible.
// Do not signal backends or assume NOLOGIN: core has SET, not role admin.
const DRAINED: &str = "
SELECT NOT EXISTS (
 SELECT FROM public.unum_capsule_stores s JOIN pg_roles r
 ON r.rolname::text IN (s.reader,s.writer,s.migrator)
 WHERE s.store_id=$1 AND (
 EXISTS (SELECT FROM pg_stat_activity a WHERE a.usesysid=r.oid AND a.datname=current_database())
 OR EXISTS (SELECT FROM pg_prepared_xacts p WHERE p.owner=r.rolname AND p.database=current_database())
 OR EXISTS (SELECT FROM pg_namespace n JOIN pg_class c ON c.relnamespace=n.oid
            WHERE n.nspname::text=s.namespace AND c.relkind IN ('r','S')
            AND (c.relacl IS NULL OR EXISTS (SELECT FROM aclexplode(c.relacl))))
 OR EXISTS (SELECT FROM pg_default_acl d JOIN pg_namespace n ON n.oid=d.defaclnamespace
            WHERE n.nspname::text=s.namespace AND d.defaclobjtype IN ('r','S')
            AND EXISTS (SELECT FROM aclexplode(d.defaclacl)))
 OR has_schema_privilege(r.oid,s.namespace,'USAGE,CREATE')
 OR has_schema_privilege(r.oid,'unum_api','USAGE,CREATE')
 OR has_function_privilege(r.oid,'unum_api.finish(text,text,bigint,text)','EXECUTE')
 ))";

async fn mark(conn: &mut AnyConnection, store: &str, state: &str) -> Result<()> {
    let updated = sqlx::query("UPDATE public.unum_capsule_stores SET state=$2 WHERE store_id=$1 AND state IN ('retired','cleaning')")
        .bind(store).bind(state).execute(conn).await?;
    ensure!(updated.rows_affected() == 1, "retirement state changed");
    Ok(())
}

pub(super) async fn retire(db: &crate::db::Db, store: &str) -> anyhow::Result<String> {
    let config = Config::load()?;
    let owner = db.owner.to_string();
    for verify_only in [false, true] {
        let mut tx = db.pool.begin().await?;
        sqlx::raw_sql("SET LOCAL search_path=pg_catalog,pg_temp; SET LOCAL lock_timeout='3s'")
            .execute(&mut *tx)
            .await?;
        let trusted: bool = sqlx::query_scalar(
            "SELECT current_user=session_user AND session_user='core'
            AND NOT (rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls)
            AND (coalesce(host(inet_server_addr()),'')=$3 OR ($3='tls' AND EXISTS(SELECT FROM pg_stat_ssl WHERE pid=pg_backend_pid() AND ssl))) AND current_database()::text=$1 AND current_setting('port')=$2
            FROM pg_roles WHERE rolname=session_user",
        )
        .bind(&config.database)
        .bind(config.port.to_string()).bind(config.addr())
        .fetch_one(&mut *tx)
        .await?;
        ensure!(trusted, "unexpected PostgreSQL host or core role");
        // Lock absent project keys too. Order matches project deletion/provision.
        sqlx::raw_sql(
            "LOCK TABLE public.capsule_projects IN SHARE MODE;
            LOCK TABLE public.unum_capsule_stores, public.unum_role_reservations IN SHARE ROW EXCLUSIVE MODE",
        )
        .execute(&mut *tx)
        .await?;
        let row = sqlx::query(
            "SELECT state,capsule,epoch,namespace,reader,writer,migrator,
            EXISTS(SELECT FROM public.capsule_projects p WHERE p.owner_id=s.owner_id
                   AND p.id=s.capsule AND p.epoch=s.epoch) AS live
            FROM public.unum_capsule_stores s WHERE owner_id=$1 AND store_id=$2 FOR UPDATE",
        )
        .bind(&owner)
        .bind(store)
        .fetch_optional(&mut *tx)
        .await?
        .context("store unavailable")?;
        let state: String = row.try_get("state")?;
        ensure!(matches!(state.as_str(), "retired" | "cleaning" | "quarantine"), "store not retired");
        let ns: String = row.try_get("namespace")?;
        let reader: String = row.try_get("reader")?;
        let writer: String = row.try_get("writer")?;
        let migrator: String = row.try_get("migrator")?;
        let epoch: String = row.try_get("epoch")?;
        let capsule: String = row.try_get("capsule")?;
        // View projects historically use the empty epoch; automations use UUIDs.
        let managed = reader.starts_with("uc_");
        let names_ok = if managed {
            super::provision::managed_names(store)
                .is_ok_and(|n| n == [reader.as_str(), writer.as_str(), migrator.as_str()])
        } else {
            !writer.starts_with("uc_") && !migrator.starts_with("uc_")
        };
        let valid = names_ok
            && !row.try_get::<bool, _>("live")?
            && crate::runtime::pods::check_id(&capsule).is_ok()
            && (epoch.is_empty() || Uuid::parse_str(&epoch).is_ok())
            && Uuid::parse_str(store)
                .is_ok_and(|id| id.to_string() == store && ns == format!("c_{}", id.simple()))
            && [reader.as_str(), writer.as_str(), migrator.as_str()]
                .into_iter()
                .all(|r| valid_ident(r) && !matches!(r, "public" | "none" | "core"))
            && sqlx::query_scalar::<_, bool>(VERIFIED).bind(store).bind(managed).fetch_one(&mut *tx).await?;
        if !valid {
            if state != "quarantine" {
                mark(&mut tx, store, "quarantine").await?;
            }
            tx.commit().await?;
            return Ok(
                "quarantine: ambiguous identity or live project; access NOT verified, manual review required"
                    .into(),
            );
        }
        if verify_only || state != "retired" {
            ensure!(state != "retired", "retirement state changed");
            let drained: bool = sqlx::query_scalar(DRAINED).bind(store).fetch_one(&mut *tx).await?;
            if drained && state == "cleaning" {
                mark(&mut tx, store, "quarantine").await?;
            }
            tx.commit().await?;
            return Ok(if drained {
                "quarantine: guest schema access revoked; data, migrator ownership and reservations retained; no purge authorized".into()
            } else {
                format!(
                    "{state}: residual sessions, prepared transactions or privileges; fence logins and review before retry"
                )
            });
        }
        // Revoke defaults and existing ACLs as grantor while the migrator can
        // resolve names. Also revoke the owner's ordinary DML/sequence rights.
        // Ownership itself is not revocable; removing schema USAGE and CREATE
        // is the final barrier. Never reassign unrelated role-owned objects.
        let roles = format!(r#""{reader}", "{writer}", "{migrator}", PUBLIC"#);
        let ddl = format!(
            r#"SET LOCAL ROLE "{migrator}";
            ALTER DEFAULT PRIVILEGES IN SCHEMA {ns} REVOKE ALL ON TABLES FROM {roles};
            ALTER DEFAULT PRIVILEGES IN SCHEMA {ns} REVOKE ALL ON SEQUENCES FROM {roles};
            REVOKE ALL ON ALL TABLES IN SCHEMA {ns} FROM {roles};
            REVOKE ALL ON ALL SEQUENCES IN SCHEMA {ns} FROM {roles};
            SET LOCAL ROLE NONE;
            REVOKE ALL ON FUNCTION unum_api.finish(text,text,bigint,text) FROM "{reader}","{writer}","{migrator}";
            REVOKE ALL ON SCHEMA unum_api FROM "{reader}","{writer}","{migrator}";
            REVOKE ALL ON SCHEMA {ns} FROM {roles}"#
        );
        sqlx::raw_sql(AssertSqlSafe(ddl)).execute(&mut *tx).await?;
        if managed {
            sqlx::query("SELECT unum_broker.fence($1::text::uuid)").bind(store).execute(&mut *tx).await?;
        }
        mark(&mut tx, store, "cleaning").await?;
        tx.commit().await?;
    }
    unreachable!()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_app::TestApp;
    use serde_json::json;
    use sqlx::{Connection, PgConnection};

    #[tokio::test]
    #[ignore = "requires fresh tools/pg-capsule-fixture/fixture.py"]
    async fn retired_store_is_fenced_and_preserved() -> Result<()> {
        let url = std::env::var("UNUM_TEST_PG_CORE")?;
        ensure!(
            url.starts_with("postgres://core@localhost:") && url.contains("/lab?host=/tmp/unum-pg-"),
            "isolated fixture only"
        );
        crate::runtime::pg_store::configure(&url, None)?;
        let test = TestApp::open(&url, None).await?;
        let app = &test.app;
        let db = &app.store.db;
        let step = std::env::var("UNUM_TEST_RETIREMENT_STEP").unwrap_or_default();
        let store: String = if step == "after" {
            sqlx::query_scalar("SELECT store_id FROM public.unum_capsule_stores WHERE owner_id=$1 AND capsule='a' AND state='cleaning'").bind(db.owner.to_string()).fetch_one(&db.pool).await?
        } else {
            let mut stores = Vec::new();
            for id in ["a", "b", "c"] {
                let source = serde_json::from_value(json!({"id":id,"title":"Fixture","revision":0,
                "files":{"server.js":"export default {async fetch(){return Response.json(true)}}",
                "capsule.json":json!({"database":true,"tools":{}}).to_string()}}))?;
                app.runtime.put_pod(source, false).await?;
                let store = super::super::provision::provision(
                    db,
                    id,
                    [&format!("p_{id}_read"), &format!("p_{id}_write"), &format!("p_{id}_migrate")],
                )
                .await?;
                assert!(retire(db, &store).await.is_err());
                // Simulate the persisted post-trigger state without deleting a project.
                sqlx::query("UPDATE public.unum_capsule_stores SET state='retired' WHERE store_id=$1")
                    .bind(&store)
                    .execute(&db.pool)
                    .await?;
                if id != "b" {
                    sqlx::query("UPDATE public.capsule_projects SET active_pg_store_id=NULL,epoch=gen_random_uuid()::text WHERE owner_id=$1 AND id=$2")
                    .bind(db.owner.to_string()).bind(id).execute(&db.pool).await?;
                }
                stores.push(store);
            }
            let store = &stores[0];
            assert!(retire(&db.scoped(Uuid::new_v4()), store).await.is_err());
            assert!(retire(db, &stores[1]).await?.contains("NOT verified"));
            sqlx::query(
                "UPDATE public.unum_role_reservations SET role_name='mismatch' WHERE role_name='p_c_read'",
            )
            .execute(&db.pool)
            .await?;
            assert!(retire(db, &stores[2]).await?.contains("NOT verified"));
            let ns = format!("c_{}", Uuid::parse_str(store)?.simple());
            let mut tx = db.pool.begin().await?;
            sqlx::raw_sql(AssertSqlSafe(format!(
                "SET LOCAL ROLE p_a_migrate;
            CREATE TABLE {ns}.items(id serial PRIMARY KEY); INSERT INTO {ns}.items DEFAULT VALUES"
            )))
            .execute(&mut *tx)
            .await?;
            tx.commit().await?;
            let cfg = Config::load()?;
            let options = cfg.options("p_a_read");
            let guest = PgConnection::connect_with(&options).await?;
            assert!(retire(db, store).await?.starts_with("cleaning:"));
            guest.close().await?;
            if step == "before" {
                return Ok(());
            }
            store.clone()
        };
        let store = &store;
        let ns = format!("c_{}", Uuid::parse_str(store)?.simple());
        // Closing the client can precede backend exit by a scheduler tick.
        let result = tokio::time::timeout(std::time::Duration::from_secs(3), async {
            loop {
                let result = retire(db, store).await?;
                if !result.starts_with("cleaning:") {
                    return Ok::<_, anyhow::Error>(result);
                }
                tokio::time::sleep(std::time::Duration::from_millis(25)).await;
            }
        })
        .await??;
        assert!(result.starts_with("quarantine: guest"), "{result}");
        assert_eq!(retire(db, store).await?, result);
        let preserved: bool = sqlx::query_scalar("SELECT EXISTS (SELECT FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
            WHERE n.nspname::text=$1 AND c.relname='items' AND c.relowner='p_a_migrate'::regrole
            AND NOT has_table_privilege('p_a_read',c.oid,'SELECT')
            AND NOT has_table_privilege('p_a_write',c.oid,'INSERT'))
            AND NOT has_schema_privilege('p_a_migrate',$1,'USAGE,CREATE')
            AND (SELECT count(*) FROM public.unum_role_reservations WHERE store_id=$2)=3
            AND (SELECT bool_and(has_schema_privilege(reader::name,namespace,'USAGE')) FROM public.unum_capsule_stores WHERE store_id<>$2)")
            .bind(&ns).bind(store).fetch_one(&db.pool).await?;
        assert!(preserved);
        Ok(())
    }
}
