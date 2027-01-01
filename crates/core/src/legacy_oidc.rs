//! Upgrade bridge for pre-directory installations. Never grant a new login
//! the primary account by email or by order of arrival. An operator may
//! supply the exact old issuer and client-specific subject once, offline.
use crate::{
    PRIMARY,
    api::oidc,
    store::{Store, audit},
};
use anyhow::{Result, ensure};

pub(crate) async fn restore(store: &Store, issuer: &str, subject: &str) -> Result<()> {
    ensure!(store.is_configured().await?, "New installation: use normal setup");
    ensure!(
        !issuer.is_empty() && !subject.trim().is_empty() && !subject.contains('\0'),
        "Missing OIDC identity"
    );
    let key = oidc::identity_key(issuer, subject);
    let mut tx = store.db.pool.begin().await?;
    let id = PRIMARY.to_string();
    ensure!(
        sqlx::query(
            "SELECT 1 FROM accounts WHERE id=$1 AND is_primary=1 AND status='active' AND role='admin'"
        )
        .bind(&id)
        .fetch_optional(&mut *tx)
        .await?
        .is_some(),
        "Primary account is not an active administrator"
    );
    ensure!(
        sqlx::query("SELECT 1 FROM oidc_identities WHERE owner_id=$1 OR identity_hash=$2")
            .bind(&id)
            .bind(&key)
            .fetch_optional(&mut *tx)
            .await?
            .is_none(),
        "Account or identity already linked; refusing reassignment"
    );
    ensure!(
        sqlx::query(
            "SELECT 1 FROM sessions WHERE owner_id=$1 AND identity_hash IS NOT NULL AND identity_hash<>$2"
        )
        .bind(&id)
        .bind(&key)
        .fetch_optional(&mut *tx)
        .await?
        .is_none(),
        "Identity does not match existing administrator sessions"
    );
    sqlx::query("INSERT INTO oidc_identities(identity_hash,issuer,owner_id) VALUES($1,$2,$3)")
        .bind(&key)
        .bind(issuer)
        .bind(&id)
        .execute(&mut *tx)
        .await?;
    store.cancel_reset(&mut tx).await?;
    store.delete_sessions(&mut tx).await?;
    audit(&mut tx, PRIMARY, PRIMARY, "legacy_oidc_restore").await?;
    tx.commit().await?;
    Ok(())
}

pub(crate) async fn run(store: &Store, auth: &oidc::Auth) -> Result<()> {
    let issuer = auth.issuer().ok_or_else(|| anyhow::anyhow!("OIDC must be configured"))?;
    let mut subject = String::new();
    eprintln!("Read the original administrator's client-specific OIDC subject from stdin (one line).");
    std::io::stdin().read_line(&mut subject)?;
    restore(store, issuer, subject.trim_end_matches(['\r', '\n'])).await?;
    eprintln!("Original administrator linked; existing sessions revoked. Start normally.");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{api::accounts, db::Db};
    const ISSUER: &str = "https://identity.example.test";

    #[tokio::test]
    async fn sessionless_legacy_admin_is_recovered_once_without_resetting_data() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        exercise_upgrade(unum_test_db::for_path(&tmp.path().join("legacy.db")).await?).await
    }

    #[tokio::test]
    #[ignore = "requires an empty disposable UNUM_TEST_POSTGRES_URL"]
    async fn postgres_sessionless_oidc_upgrade() -> Result<()> {
        exercise_upgrade(std::env::var("UNUM_TEST_POSTGRES_URL")?).await
    }

    async fn exercise_upgrade(url: String) -> Result<()> {
        let db = Db::connect_until(&url, 38).await?;
        sqlx::query("INSERT INTO settings(key,value) VALUES ('setup_completed','true')")
            .execute(&db.pool)
            .await?;
        sqlx::query(
            "INSERT INTO conversations(id,title,created_at,updated_at) VALUES ('old','retained',1,1)",
        )
        .execute(&db.pool)
        .await?;
        db.migrate().await?;
        let store = Store::new(db.clone());
        assert!(restore(&store, ISSUER, "").await.is_err());
        restore(&store, ISSUER, "original").await?;
        db.pool.close().await;
        let db = Db::connect(&url).await?;
        let store = Store::new(db.clone());
        assert!(restore(&store, ISSUER, "replacement").await.is_err());
        let admin = accounts::list(&db).await?.remove(0);
        assert_eq!(admin.id, PRIMARY);
        assert!(admin.has_oidc && !admin.has_password);
        assert_eq!(
            sqlx::query_scalar::<_, String>("SELECT identity_hash FROM oidc_identities")
                .fetch_one(&db.pool)
                .await?,
            oidc::identity_key(ISSUER, "original")
        );
        assert_eq!(
            sqlx::query_scalar::<_, String>(
                "SELECT title FROM conversations WHERE owner_id=$1 AND is_main=0"
            )
            .bind(PRIMARY.to_string())
            .fetch_one(&db.pool)
            .await?,
            "retained"
        );
        assert_eq!(
            sqlx::query_scalar::<_, i64>(
                "SELECT COUNT(*) FROM account_audit WHERE action='legacy_oidc_restore'"
            )
            .fetch_one(&db.pool)
            .await?,
            1
        );
        Ok(())
    }

    #[tokio::test]
    async fn restoration_fails_closed_for_fresh_or_conflicting_installations() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let store = Store::new(db.clone());
        assert!(restore(&store, ISSUER, "original").await.is_err());
        sqlx::query("INSERT INTO settings(owner_id,key,value) VALUES($1,'setup_completed','true')")
            .bind(PRIMARY.to_string())
            .execute(&db.pool)
            .await?;
        let (_, token) = store.create_session("legacy", Some(oidc::identity_key(ISSUER, "original"))).await?;
        assert!(restore(&store, ISSUER, "another").await.is_err());
        assert!(restore(&store, "https://other.example.test", "original").await.is_err());
        assert!(store.resolve(&token).await?.is_some());
        restore(&store, ISSUER, "original").await?;
        assert!(store.resolve(&token).await?.is_none());
        Ok(())
    }
}
