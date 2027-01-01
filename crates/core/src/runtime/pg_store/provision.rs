//! Trusted installation only. Neither the manifest nor guest SQL may choose roles.
use super::{Config, access, requested, valid_ident};
use anyhow::{Context, Result, ensure};
use sqlx::{AssertSqlSafe, Connection, PgConnection};
use uuid::Uuid;

// The broker or deployment creates isolated logins. Core can SET ROLE but may neither
// inherit their privileges nor delegate membership. Reject pre-existing object
// ownership, ACLs and default privileges in this database, even on hidden objects.
const CHECK_ROLES: &str = "
    SELECT count(*) FROM pg_roles r
    WHERE r.rolname::text IN ($1,$2,$3) AND r.rolcanlogin
      AND NOT (r.rolsuper OR r.rolinherit OR r.rolcreaterole OR r.rolcreatedb
               OR r.rolreplication OR r.rolbypassrls)
      AND has_database_privilege(r.oid,current_database(),'CONNECT')
      AND NOT has_database_privilege(r.oid,current_database(),'TEMP,CREATE,CONNECT WITH GRANT OPTION')
      AND NOT EXISTS (SELECT FROM pg_auth_members m WHERE m.member=r.oid)
      AND EXISTS (SELECT FROM pg_auth_members m WHERE m.roleid=r.oid
                  AND m.member='core'::regrole AND m.set_option)
      AND NOT EXISTS (SELECT FROM pg_auth_members m WHERE m.roleid=r.oid
                      AND (m.member<>'core'::regrole OR m.admin_option OR m.inherit_option)
                      AND NOT ($4 AND m.admin_option AND NOT m.set_option AND NOT m.inherit_option
                          AND m.member=to_regrole('unum_role_admin')))
      AND NOT EXISTS (SELECT FROM pg_namespace n
                      WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.oid<>pg_my_temp_schema()
                      AND has_schema_privilege(r.oid,n.oid,'USAGE,CREATE'))
      AND NOT EXISTS (SELECT FROM pg_shdepend d
                      WHERE d.dbid=(SELECT oid FROM pg_database WHERE datname=current_database())
                      AND d.refclassid='pg_authid'::regclass AND d.refobjid=r.oid)
      AND NOT EXISTS (SELECT FROM public.unum_capsule_stores s
                      WHERE r.rolname::text IN (s.reader,s.writer,s.migrator))";

#[cfg(test)]
pub(in crate::runtime) async fn provision(db: &crate::db::Db, id: &str, roles: [&str; 3]) -> Result<String> {
    enroll(db, id, Some(roles)).await
}
pub(super) async fn enroll(db: &crate::db::Db, id: &str, roles: Option<[&str; 3]>) -> Result<String> {
    enroll_checked(db, id, roles, None).await
}
pub(super) async fn enroll_checked(
    db: &crate::db::Db,
    id: &str,
    roles: Option<[&str; 3]>,
    expected: Option<(&str, &str)>,
) -> Result<String> {
    let owner = db.owner.to_string();
    let access = access::load_db(db, id).await?;
    let mut tx = db.pool.begin().await?;
    sqlx::query("SET LOCAL lock_timeout='3s'").execute(&mut *tx).await?;
    // Grant updates, source changes and deletion take this same project lock.
    let (epoch, revision, files): (String, i64, String) = sqlx::query_as(
        "SELECT p.epoch,p.revision,p.files FROM public.capsule_projects p
         WHERE p.owner_id=$1 AND p.id=$2 FOR UPDATE OF p",
    )
    .bind(&owner)
    .bind(id)
    .fetch_optional(&mut *tx)
    .await?
    .context("missing capsule")?;
    let saved: Option<String> =
        sqlx::query_scalar("SELECT value FROM public.settings WHERE owner_id=$1 AND key=$2")
            .bind(&owner)
            .bind(access::key(id))
            .fetch_optional(&mut *tx)
            .await?;
    // Match access::stamp, including a possible delete/recreate before the lock.
    let digest = crate::runtime::script_digest(&serde_json::json!([epoch, revision, saved]));
    ensure!(i64::from_str_radix(&digest[..13], 16)? == access.revision, "capsule access changed");
    ensure!(requested(&serde_json::from_str(&files)?), "PostgreSQL not requested");
    let scope = access::account_scope(&mut tx, &owner, &access).await?;
    if let Some((stamp, expected_scope)) = expected {
        ensure!(scope == expected_scope && !epoch.is_empty(), "scope changed or legacy project");
        let (current,selected):(String,Option<String>)=sqlx::query_as("SELECT epoch||':'||revision||':'||generation,active_pg_store_id FROM public.capsule_projects WHERE owner_id=$1 AND id=$2").bind(&owner).bind(id).fetch_one(&mut *tx).await?;
        ensure!(current == stamp, "project changed");
        if let Some(existing) = selected {
            return Ok(existing);
        }
    }
    // Never replace a retired or ambiguous store, or reuse a different identity.
    let prior:bool=sqlx::query_scalar("SELECT EXISTS(SELECT FROM public.unum_capsule_stores WHERE owner_id=$1 AND capsule=$2 AND epoch=$3 AND (account_scope=$4 OR state<>'active'))").bind(&owner).bind(id).bind(&epoch).bind(&scope).fetch_one(&mut *tx).await?;
    ensure!(!prior, "previous store requires review");
    let store = allocate(&mut tx, Target { owner: &owner, id, epoch: &epoch, scope: &scope }, roles).await?;
    select_store(&mut tx, &owner, id, &store).await?;
    tx.commit().await.map_err(|_| super::fault("SQL_COMMIT_UNKNOWN"))?;
    Ok(store)
}

struct Target<'a> {
    pub owner: &'a str,
    pub id: &'a str,
    pub epoch: &'a str,
    pub scope: &'a str,
}
async fn allocate(
    conn: &mut sqlx::AnyConnection,
    target: Target<'_>,
    roles: Option<[&str; 3]>,
) -> Result<String> {
    let Target { owner, id, epoch, scope } = target;
    let config = Config::load()?;

    sqlx::query("SET LOCAL search_path = pg_catalog, public, pg_temp").execute(&mut *conn).await?;
    let started: String = sqlx::query_scalar(
        "SELECT extract(epoch FROM pg_postmaster_start_time())::text||':'||coalesce(host(inet_server_addr()),'') FROM pg_roles
         WHERE rolname=session_user AND current_user=session_user AND session_user='core'
         AND NOT (rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls)
         AND current_database()::text=$1 AND current_setting('port')=$2
         AND (coalesce(host(inet_server_addr()),'')=$3 OR ($3='tls' AND EXISTS(SELECT FROM pg_stat_ssl WHERE pid=pg_backend_pid() AND ssl)))",
    )
    .bind(&config.database)
    .bind(config.port.to_string())
    .bind(config.addr())
    .fetch_optional(&mut *conn)
    .await?
    .context("unexpected PostgreSQL host or core role")?;
    let store = Uuid::new_v4();
    let ns = format!("c_{}", store.simple());
    let store = store.to_string();
    let managed = roles.is_none();
    let issued;
    let roles = if let Some(triple) = roles {
        ensure!(triple.iter().all(|r| !r.starts_with("uc_")), "reserved managed login");
        triple
    } else {
        issued = managed_names(&store)?;
        config.issue(conn, &store, &issued).await?;
        issued.each_ref().map(String::as_str)
    };
    let [reader, writer, migrator] = roles;
    ensure!(
        roles.iter().all(|r| valid_ident(r) && !matches!(*r, "public" | "core" | "none"))
            && reader != writer
            && reader != migrator
            && writer != migrator,
        "invalid store roles"
    );
    let count: i64 = sqlx::query_scalar(CHECK_ROLES)
        .bind(reader)
        .bind(writer)
        .bind(migrator)
        .bind(managed)
        .fetch_one(&mut *conn)
        .await?;
    ensure!(count == 3, "missing, unsafe or previously reserved store roles");
    // A new login is invisible outside this transaction until commit. The
    // runtime validates the actual login and server before any guest SQL.
    for role in roles.into_iter().filter(|_| !managed) {
        let options = config.options(role);
        let mut conn = PgConnection::connect_with(&options).await?;
        let valid: bool = sqlx::query_scalar(
            "SELECT current_user=session_user AND session_user::text=$1
             AND pg_catalog.current_database()::text=$2
             AND extract(epoch FROM pg_catalog.pg_postmaster_start_time())::text||':'||coalesce(pg_catalog.host(pg_catalog.inet_server_addr()),'')=$3",
        )
        .bind(role)
        .bind(&config.database)
        .bind(&started)
        .fetch_one(&mut conn)
        .await?;
        ensure!(valid, "unexpected store login or server");
    }

    // The registry's trigger reserves all three slots across concurrent installs.
    // No active row is visible until the schema and grants have also committed.
    sqlx::query(
        "INSERT INTO public.unum_capsule_stores
        (store_id,owner_id,capsule,epoch,account_scope,namespace,reader,writer,migrator,state)
        VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,'active')",
    )
    .bind(&store)
    .bind(owner)
    .bind(id)
    .bind(epoch)
    .bind(scope)
    .bind(&ns)
    .bind(reader)
    .bind(writer)
    .bind(migrator)
    .execute(&mut *conn)
    .await?;
    // Only generated or validated identifiers enter this batch. Create the
    // migration ledger before enabling default grants for user tables.
    let ddl = format!(
        r#"
        CREATE SCHEMA {ns} AUTHORIZATION core;
        REVOKE ALL ON SCHEMA {ns} FROM PUBLIC;
        GRANT USAGE ON SCHEMA {ns} TO "{reader}", "{writer}", "{migrator}";
        GRANT CREATE ON SCHEMA {ns} TO "{migrator}";
        GRANT USAGE ON SCHEMA unum_api TO "{writer}", "{migrator}";
        GRANT EXECUTE ON FUNCTION unum_api.finish(text,text,bigint,text) TO "{writer}", "{migrator}";
        SET LOCAL ROLE "{migrator}";
        CREATE TABLE {ns}.unum_migrations(version bigint PRIMARY KEY, digest text NOT NULL);
        ALTER DEFAULT PRIVILEGES IN SCHEMA {ns} GRANT SELECT ON TABLES TO "{reader}";
        ALTER DEFAULT PRIVILEGES IN SCHEMA {ns} GRANT SELECT,INSERT,UPDATE,DELETE ON TABLES TO "{writer}";
        ALTER DEFAULT PRIVILEGES IN SCHEMA {ns} GRANT USAGE ON SEQUENCES TO "{writer}";
        "#
    );
    sqlx::raw_sql(AssertSqlSafe(ddl)).execute(&mut *conn).await?;
    sqlx::query("SET LOCAL ROLE NONE").execute(conn).await?;
    Ok(store)
}

async fn select_store(conn: &mut sqlx::AnyConnection, owner: &str, id: &str, store: &str) -> Result<()> {
    sqlx::query("INSERT INTO public.settings(owner_id,key,value) VALUES($1,'policy',$2) ON CONFLICT(owner_id,key) DO NOTHING").bind(owner).bind(serde_json::to_string(&unum_proto::policy::Policy::default())?).execute(&mut *conn).await?;
    ensure!(sqlx::query("UPDATE public.capsule_projects SET active_pg_store_id=$3 WHERE owner_id=$1 AND id=$2 AND active_pg_store_id IS NULL").bind(owner).bind(id).bind(store).execute(conn).await?.rows_affected()==1,"store already selected");
    Ok(())
}

pub(super) fn managed_names(store: &str) -> Result<[String; 3]> {
    let id = Uuid::parse_str(store)?.simple();
    Ok(["r", "w", "m"].map(|slot| format!("uc_{id}_{slot}")))
}
