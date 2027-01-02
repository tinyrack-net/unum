//! Shared account directory. Commit credential, session and audit changes together.
use super::*;
use crate::{
    db::Db,
    store::{audit, hash_password},
};
use sqlx::{Row, postgres::PgRow};
use unum_proto::client::{
    Account, AccountPatch, CreateAccount, PasswordResetCode, ProfilePatch, ResetPasswordRequest,
};

mod resources;
pub(crate) use resources::load_resources;

pub(crate) fn routes() -> Router {
    Router::new()
        .route("/me", get(me).patch(profile))
        .route("/admin/resources", get(resources::read).put(resources::update))
        .route("/admin/users", get(users).post(create))
        .route("/admin/users/{id}", axum::routing::patch(update))
        .route("/admin/users/{id}/sessions", delete(revoke))
        .route("/admin/users/{id}/password-reset", post(issue))
        .route("/auth/reset", post(reset))
        .layer(axum::middleware::map_response(|mut response: Response| async move {
            response
                .headers_mut()
                .insert(axum::http::header::CACHE_CONTROL, axum::http::HeaderValue::from_static("no-store"));
            response
        }))
}

// Project presence only. Neither hash, issuer nor subject belongs in a directory response.
macro_rules! directory {
    ($filter:literal) => {
        concat!(
            "SELECT id,email,display_name,role,status,
        CAST(CASE WHEN password_hash IS NOT NULL THEN 1 ELSE 0 END AS BIGINT) AS has_password,
        CAST(CASE WHEN EXISTS (SELECT 1 FROM oidc_identities i WHERE i.owner_id=accounts.id)
            THEN 1 ELSE 0 END AS BIGINT) AS has_oidc FROM accounts ",
            $filter
        )
    };
}
fn account(row: PgRow) -> anyhow::Result<Account> {
    Ok(Account {
        id: Uuid::parse_str(&row.try_get::<String, _>("id")?)?,
        email: row.try_get("email")?,
        display_name: row.try_get("display_name")?,
        role: row.try_get("role")?,
        status: row.try_get("status")?,
        has_password: row.try_get::<i64, _>("has_password")? != 0,
        has_oidc: row.try_get::<i64, _>("has_oidc")? != 0,
    })
}

pub(crate) async fn list(db: &Db) -> anyhow::Result<Vec<Account>> {
    sqlx::query(directory!("ORDER BY is_primary DESC, email"))
        .fetch_all(&db.pool)
        .await?
        .into_iter()
        .map(account)
        .collect()
}

pub(crate) async fn by_email(db: &Db, email: &str) -> anyhow::Result<Option<Account>> {
    sqlx::query(directory!("WHERE email=$1"))
        .bind(email.trim().to_ascii_lowercase())
        .fetch_optional(&db.pool)
        .await?
        .map(account)
        .transpose()
}

pub(crate) fn valid_email(email: &str) -> bool {
    let email = email.trim();
    let Some((local, domain)) = email.split_once('@') else { return false };
    email.len() <= 254
        && !local.is_empty()
        && local.len() <= 64
        && !local.starts_with('.')
        && !local.ends_with('.')
        && !local.contains("..")
        && local.bytes().all(|b| b.is_ascii_alphanumeric() || b".!#$%&'*+-/=?^_`{|}~".contains(&b))
        && domain.contains('.')
        && domain.split('.').all(|label| {
            !label.is_empty()
                && label.len() <= 63
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
}

pub(crate) async fn bootstrap(db: &Db, email: &str) -> anyhow::Result<Account> {
    // The migration creates the owner before the startup email is known.
    // A bootstrap audit entry marks initialization even if the email is the fallback.
    let mut tx = db.pool.begin().await?;
    if sqlx::query("SELECT 1 FROM account_audit WHERE action='bootstrap'")
        .fetch_optional(&mut *tx)
        .await?
        .is_none()
    {
        let email = email.trim();
        let email = if email.is_empty() { "admin@localhost.invalid" } else { email };
        anyhow::ensure!(valid_email(email), "invalid email");
        sqlx::query("UPDATE accounts SET email=$1 WHERE id=$2")
            .bind(email.to_ascii_lowercase())
            .bind(crate::PRIMARY.to_string())
            .execute(&mut *tx)
            .await?;
        audit(&mut tx, crate::PRIMARY, crate::PRIMARY, "bootstrap").await?;
    }
    let primary = account(sqlx::query(directory!("WHERE is_primary=1")).fetch_one(&mut *tx).await?)?;
    tx.commit().await?;
    Ok(primary)
}

async fn insert(db: &Db, actor: Uuid, a: &Account, password: &str) -> anyhow::Result<()> {
    let hash = hash_password(password)?;
    let mut tx = db.pool.begin().await?;
    sqlx::query(
        "INSERT INTO accounts(id,email,display_name,role,status,password_hash) VALUES ($1,$2,$3,$4,$5,$6)",
    )
    .bind(a.id.to_string())
    .bind(&a.email)
    .bind(&a.display_name)
    .bind(&a.role)
    .bind(&a.status)
    .bind(hash)
    .execute(&mut *tx)
    .await?;
    audit(&mut tx, actor, a.id, "create").await?;
    tx.commit().await?;
    Ok(())
}

fn unavailable(_: impl std::fmt::Display) -> ApiError {
    ApiError::new(StatusCode::SERVICE_UNAVAILABLE, "account service unavailable")
}
fn invalid(message: &str) -> ApiError {
    ApiError::new(StatusCode::BAD_REQUEST, message)
}
fn forbidden() -> ApiError {
    ApiError::new(StatusCode::FORBIDDEN, "account operation not permitted")
}

async fn lookup(db: &Db, id: Uuid) -> Result<Account, ApiError> {
    let row = sqlx::query(directory!("WHERE id=$1"))
        .bind(id.to_string())
        .fetch_optional(&db.pool)
        .await
        .map_err(unavailable)?
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "account not found"))?;
    account(row).map_err(unavailable)
}

// Recheck after taking the writer lock: the requester could have been
// demoted, disabled or signed out while waiting for an earlier operation.
async fn authorize(app: &AppState, session: Session, admin: bool) -> Result<Account, ApiError> {
    let a = lookup(&app.accounts.db, app.owner).await?;
    if a.status != "active" || (admin && a.role != "admin") {
        return Err(forbidden());
    }
    if sqlx::query("SELECT 1 FROM sessions WHERE id=$1 AND owner_id=$2")
        .bind(session.id.to_string())
        .bind(app.owner.to_string())
        .fetch_optional(&app.store.db.pool)
        .await
        .map_err(unavailable)?
        .is_none()
    {
        return Err(ApiError::new(StatusCode::UNAUTHORIZED, "session expired"));
    }
    Ok(a)
}

pub(super) async fn authorize_direct(
    app: &AppState,
    session: Session,
    admin: bool,
) -> Result<(), StatusCode> {
    if session.owner != app.owner {
        return Err(StatusCode::FORBIDDEN);
    }
    // Check the session and its binding in one snapshot. Revocation deletes
    // both rows; absence of a binding by itself is never proof of direct login.
    let allowed: Option<i64> = sqlx::query_scalar(
        "SELECT CAST(CASE WHEN a.status='active' AND (CAST($3 AS BIGINT)=0 OR a.role='admin') AND d.session_id IS NULL
         THEN 1 ELSE 0 END AS BIGINT) FROM sessions s JOIN accounts a ON a.id=s.owner_id
         LEFT JOIN connect_devices d ON d.session_id=s.id WHERE s.owner_id=$1 AND s.id=$2",
    )
    .bind(app.owner.to_string())
    .bind(session.id.to_string())
    .bind(i64::from(admin))
    .fetch_optional(&app.store.db.pool)
    .await
    .map_err(|_| StatusCode::SERVICE_UNAVAILABLE)?;
    match allowed {
        Some(1) => Ok(()),
        Some(_) => Err(StatusCode::FORBIDDEN),
        None => Err(StatusCode::UNAUTHORIZED),
    }
}

async fn me(Extension(app): Extension<AppState>, Authed(s): Authed) -> ApiResult<Account> {
    authorize(&app, s, false).await.map(Json)
}
async fn users(Extension(app): Extension<AppState>, Authed(s): Authed) -> ApiResult<Vec<Account>> {
    authorize(&app, s, true).await?;
    list(&app.accounts.db).await.map(Json).map_err(unavailable)
}

async fn validate(db: &Db, a: &mut Account) -> Result<(), ApiError> {
    a.email = a.email.trim().to_ascii_lowercase();
    a.display_name = a.display_name.trim().to_owned();
    if !valid_email(&a.email) {
        return Err(invalid("invalid email"));
    }
    if !(1..=80).contains(&a.display_name.chars().count()) || a.display_name.chars().any(char::is_control) {
        return Err(invalid("invalid display name"));
    }
    if !matches!(a.role.as_str(), "admin" | "user") || !matches!(a.status.as_str(), "active" | "disabled") {
        return Err(invalid("invalid role or status"));
    }
    if by_email(db, &a.email).await.map_err(unavailable)?.is_some_and(|other| other.id != a.id) {
        return Err(ApiError::new(StatusCode::CONFLICT, "email already in use"));
    }
    Ok(())
}

fn check_password(password: &str) -> Result<(), ApiError> {
    if password.chars().count() < 8 {
        return Err(invalid("password must be at least 8 characters"));
    }
    Ok(())
}

async fn create(
    Extension(app): Extension<AppState>,
    Authed(s): Authed,
    Json(req): Json<CreateAccount>,
) -> ApiResult<Account> {
    let registry = &app.accounts;
    let _guard = registry.write.lock().await;
    authorize(&app, s, true).await?;
    app.auth.require_password()?;
    let mut a = Account {
        has_password: true,
        has_oidc: false,
        id: Uuid::new_v4(),
        email: req.email,
        display_name: req.display_name,
        role: req.role,
        status: "active".into(),
    };
    validate(&registry.db, &mut a).await?;
    check_password(&req.password)?;
    insert(&registry.db, app.owner, &a, &req.password).await.map_err(unavailable)?;
    Ok(Json(a))
}

async fn profile(
    Extension(app): Extension<AppState>,
    Authed(s): Authed,
    Json(req): Json<ProfilePatch>,
) -> ApiResult<Account> {
    let _guard = app.accounts.write.lock().await;
    let a = authorize(&app, s, false).await?;
    change(
        &app,
        a,
        AccountPatch { email: req.email, display_name: req.display_name, role: None, status: None },
    )
    .await
}

async fn update(
    Extension(app): Extension<AppState>,
    Authed(s): Authed,
    Path(id): Path<Uuid>,
    Json(req): Json<AccountPatch>,
) -> ApiResult<Account> {
    let _guard = app.accounts.write.lock().await;
    authorize(&app, s, true).await?;
    let a = lookup(&app.accounts.db, id).await?;
    change(&app, a, req).await
}

fn disconnect(app: &AppState, revoked: Vec<Uuid>) {
    for session in revoked {
        app.runtime.deliveries.revoke(app.owner, session);
    }
    app.diagnostics.clear();
    app.devices.clear();
}

async fn change(app: &AppState, old: Account, patch: AccountPatch) -> ApiResult<Account> {
    let db = &app.accounts.db;
    let mut a = old.clone();
    if let Some(v) = patch.email {
        a.email = v;
    }
    if let Some(v) = patch.display_name {
        a.display_name = v;
    }
    if let Some(v) = patch.role {
        a.role = v;
    }
    if let Some(v) = patch.status {
        a.status = v;
    }
    validate(db, &mut a).await?;
    let permissions_changed = old.role != a.role || old.status != a.status;
    // Only another active administrator can remove admin rights or disable
    // an account. With serialized writes this also protects the last admin.
    if permissions_changed && app.owner == a.id {
        return Err(forbidden());
    }
    if a == old {
        return Ok(Json(a));
    }
    let child = app.for_owner(a.id);
    let mut tx = db.pool.begin().await.map_err(unavailable)?;
    if permissions_changed || old.email != a.email {
        child.store.cancel_reset(&mut tx).await.map_err(unavailable)?;
    }
    let revoked = if permissions_changed {
        Some(child.store.delete_sessions(&mut tx).await.map_err(unavailable)?)
    } else {
        None
    };
    sqlx::query("UPDATE accounts SET email=$1,display_name=$2,role=$3,status=$4 WHERE id=$5")
        .bind(&a.email)
        .bind(&a.display_name)
        .bind(&a.role)
        .bind(&a.status)
        .bind(a.id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(unavailable)?;
    for (changed, action) in [
        (old.email != a.email, "email"),
        (old.display_name != a.display_name, "display_name"),
        (old.role != a.role, a.role.as_str()),
        (old.status != a.status, a.status.as_str()),
    ] {
        if changed {
            audit(&mut tx, app.owner, a.id, action).await.map_err(unavailable)?;
        }
    }
    tx.commit().await.map_err(unavailable)?;
    if let Some(ids) = revoked {
        child.store.sessions_revoked();
        disconnect(&child, ids);
    }
    if old.status != a.status {
        if a.status == "disabled" { child.disable() } else { child.enable() }
    }
    Ok(Json(a))
}

async fn revoke(
    Extension(app): Extension<AppState>,
    Authed(s): Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    let _guard = app.accounts.write.lock().await;
    authorize(&app, s, true).await?;
    lookup(&app.accounts.db, id).await?;
    let child = app.for_owner(id);
    let mut tx = app.accounts.db.pool.begin().await.map_err(unavailable)?;
    let ids = child.store.delete_sessions(&mut tx).await.map_err(unavailable)?;
    audit(&mut tx, app.owner, id, "revoke_sessions").await.map_err(unavailable)?;
    tx.commit().await.map_err(unavailable)?;
    child.store.sessions_revoked();
    disconnect(&child, ids);
    Ok(StatusCode::NO_CONTENT)
}

async fn issue(
    Extension(app): Extension<AppState>,
    Authed(s): Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<PasswordResetCode> {
    let _guard = app.accounts.write.lock().await;
    authorize(&app, s, true).await?;
    app.auth.require_password()?;
    let a = lookup(&app.accounts.db, id).await?;
    if !a.has_password || a.status != "active" || app.owner == id {
        return Err(forbidden());
    }
    let child = app.for_owner(id);
    let code = child.store.issue_reset(app.owner).await.map_err(unavailable)?;
    Ok(Json(PasswordResetCode { code }))
}

async fn reset(
    Extension(app): Extension<AppState>,
    Json(req): Json<ResetPasswordRequest>,
) -> Result<StatusCode, ApiError> {
    app.auth.require_password()?;
    check_password(&req.password)?;
    let rejected = || invalid("invalid or expired reset code");
    if req.code.len() != 64 || !valid_email(&req.email) {
        return Err(rejected());
    }
    let _guard = app.accounts.write.lock().await;
    let db = &app.accounts.db;
    let a = by_email(db, &req.email)
        .await
        .map_err(unavailable)?
        .filter(|a| a.status == "active" && a.has_password)
        .ok_or_else(rejected)?;
    let child = app.for_owner(a.id);
    let ids = child
        .store
        .redeem_reset(&req.code, &req.password)
        .await
        .map_err(unavailable)?
        .ok_or_else(rejected)?;
    disconnect(&child, ids);
    Ok(StatusCode::NO_CONTENT)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn primary_and_directory_survive_rename_and_restart() -> anyhow::Result<()> {
        let dir = tempfile::tempdir()?;
        let url = unum_test_db::for_path(&dir.path().join("directory.db")).await?;
        let db = Db::connect(&url).await?;
        let admin = bootstrap(&db, "").await?;
        assert_eq!(admin.email, "admin@localhost.invalid");
        assert_eq!(admin.role, "admin");
        let mut other = Account {
            has_password: true,
            id: Uuid::new_v4(),
            email: "  ADMIN@LOCALHOST.invalid ".into(),
            ..admin.clone()
        };
        assert!(matches!(validate(&db, &mut other).await, Err(ApiError(StatusCode::CONFLICT, ..))));
        other.email = " Other@Example.org ".into();
        assert!(validate(&db, &mut other).await.is_ok());
        insert(&db, admin.id, &other, "test credential").await?;
        sqlx::query("UPDATE accounts SET email='renamed@example.org' WHERE is_primary=1")
            .execute(&db.pool)
            .await?;
        db.pool.close().await;
        let db = Db::connect(&url).await?;
        let restored = bootstrap(&db, "other@example.org").await?;
        assert_eq!(restored.id, admin.id);
        assert_eq!(restored.email, "renamed@example.org");
        assert_eq!(list(&db).await?, vec![restored, other.clone()]);
        assert_eq!(by_email(&db, " OTHER@example.org").await?, Some(other));
        let actions: i64 =
            sqlx::query_scalar("SELECT COUNT(*) FROM account_audit").fetch_one(&db.pool).await?;
        assert_eq!(actions, 2);
        Ok(())
    }

    #[tokio::test]
    async fn shared_directory_keeps_session_reset_and_settings_scoped() -> anyhow::Result<()> {
        let dir = tempfile::tempdir()?;
        let db = Db::connect(&unum_test_db::for_path(&dir.path().join("shared.db")).await?).await?;
        let admin = bootstrap(&db, " Owner@Example.org ").await?;
        assert_eq!(admin.id, crate::PRIMARY);
        assert_eq!(admin.email, "owner@example.org");
        let a =
            Account { id: Uuid::new_v4(), email: "second@example.org".into(), role: "user".into(), ..admin };
        insert(&db, crate::PRIMARY, &a, "second password").await?;
        let primary = Store::new(db);
        let other = primary.scoped(a.id);
        assert!(other.llm().await?.providers.is_empty());
        assert!(other.verify_password("second password").await);
        assert!(!primary.verify_password("second password").await);
        let mut policy = other.policy().await?;
        let before = primary.policy().await?.revision;
        policy = other.set_policy(policy).await?;
        assert_eq!(primary.policy().await?.revision, before);
        assert_eq!(other.policy().await?.revision, policy.revision);
        let (_, first) = primary.create_session("one", None).await?;
        let (session, second) = other.create_session("two", None).await?;
        assert_eq!(primary.resolve(&second).await?.unwrap().owner, a.id);
        assert!(primary.authenticate(&second).await?.is_none());
        assert!(!primary.delete_session(session.id).await?);
        assert_eq!(primary.sessions().await.len(), 1);
        let code = other.issue_reset(crate::PRIMARY).await?;
        assert!(primary.redeem_reset(&code, "new password").await?.is_none());
        let revoked = primary.revocations.subscribe();
        other.apply_auth_policy(false, None).await?;
        assert!(revoked.has_changed()?);
        assert!(primary.resolve(&second).await?.is_none());
        assert!(other.redeem_reset(&code, "new password").await?.is_some());
        assert!(primary.authenticate(&first).await?.is_some());
        Ok(())
    }

    #[test]
    fn profile_cannot_set_permissions() {
        for key in ["role", "status"] {
            assert!(serde_json::from_value::<ProfilePatch>(serde_json::json!({(key): "admin"})).is_err());
        }
        for invalid in ["", "@example.org", "a@@example.org", "a b@example.org", "a@.example.org", "a@b..org"]
        {
            assert!(!valid_email(invalid));
        }
    }
}
