//! One generation per process, shared across all account scopes. A read lease
//! covers a management request; a writer drains the previous generation before
//! publishing its successor. Never expose an interactive identity on direct WS.
use super::{ServerIdentity, registration, startup, valid_origin};
use crate::{App, store::connect::settings::POLICY};
use anyhow::{Result, anyhow};
use std::{
    path::Path,
    sync::{Arc, Weak},
};
use tokio::sync::{RwLock, RwLockReadGuard};
use unum_proto::connect::http::NotificationReason;
use unum_proto::connect::{ConnectCapabilities, ConnectSettings, ConnectSettingsState as State};
use uuid::Uuid;

pub(super) fn push_supported() -> bool {
    !matches!(option_env!("UNUM_CONNECT_PUSH"), Some("0"))
}

const OFFICIAL: &str = "https://connect.unum.tinyrack.net";

fn default_origin() -> &'static str {
    option_env!("UNUM_CONNECT_ORIGIN").filter(|s| !s.is_empty()).unwrap_or(OFFICIAL).trim_end_matches('/')
}

#[derive(Default)]
enum Mode {
    #[default]
    Unavailable,
    Managed(Option<Arc<ServerIdentity>>),
    Interactive {
        origin: String,
    },
}

#[derive(Default)]
struct Runtime {
    root: Weak<App>,
    started: bool,
    identity: Option<Arc<ServerIdentity>>,
    workers: Option<registration::Workers>,
}

#[derive(Default)]
pub(crate) struct Controller {
    mode: Mode,
    managed_mobile: bool,
    system_vault: Option<vault::Vault>,
    runtime: RwLock<Runtime>,
    #[cfg(test)]
    loopback: Option<u16>,
}

impl std::fmt::Debug for Controller {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Controller(<redacted>)")
    }
}

impl Controller {
    pub(crate) async fn configure(
        pool: &sqlx::PgPool,
        vault: &Path,
        system_vault: &vault::Vault,
    ) -> Arc<Self> {
        // Even an explicit false, malformed value or lone manual key opts out
        // of interactive control. Never enumerate unrelated environment values.
        let explicit = [
            "CORE_CONNECT_ENABLED",
            "CORE_CONNECT_AUTO_IDENTITY",
            "CORE_CONNECT_REGISTER",
            "CORE_CONNECT_PUSH_ONLY",
            "CORE_CONNECT_MOBILE_NOTIFICATIONS",
            "CORE_CONNECT_LOCAL_KEYS",
            "CORE_CONNECT_IDENTITY_KEY_FILE",
            "CORE_CONNECT_SERVER_ID",
            "CORE_CONNECT_CERT_FILE",
            "CORE_CONNECT_KEY_FILE",
            "CORE_CONNECT_MANAGEMENT_TOKEN_FILE",
            "CORE_CONNECT_PUSH_KEY_FILE",
            "CORE_CONNECT_DIRECT_URL",
            "CORE_CONNECT_RELAY_URL",
        ]
        .iter()
        .any(|key| std::env::var_os(key).is_some());
        let mode = if explicit {
            Mode::Managed(startup(pool, |key| std::env::var_os(key), vault).await)
        } else {
            Self::interactive_mode(default_origin())
        };
        // Startup can fail even though the administrator opted in.
        let enabled = |name: &str| std::env::var_os(name).is_some_and(|v| v == "true");
        let managed_mobile = explicit
            && enabled("CORE_CONNECT_ENABLED")
            && (enabled("CORE_CONNECT_MOBILE_NOTIFICATIONS") || enabled("CORE_CONNECT_PUSH_ONLY"));
        Arc::new(Self {
            mode,
            managed_mobile,
            system_vault: Some(system_vault.clone()),
            ..Default::default()
        })
    }

    pub(crate) fn setup_offer(&self) -> Option<(&str, bool)> {
        match &self.mode {
            Mode::Interactive { origin } => Some((origin, push_supported())),
            _ => None,
        }
    }

    pub(crate) fn accepts_setup(&self, c: &unum_proto::connect::SetupExternalServices) -> bool {
        self.setup_offer().is_some_and(|(origin, mobile)| {
            c.policy == POLICY && c.origin == origin && (!c.mobile_notifications_enabled || mobile)
        })
    }

    #[cfg(test)]
    pub(crate) fn test_external(vault: &vault::Vault, port: u16) -> Arc<Self> {
        Arc::new(Self {
            mode: Mode::Interactive { origin: OFFICIAL.into() },
            system_vault: Some(vault.clone()),
            loopback: Some(port),
            ..Default::default()
        })
    }

    fn interactive_mode(origin: &str) -> Mode {
        if valid_origin(origin) {
            Mode::Interactive { origin: origin.trim_end_matches('/').to_owned() }
        } else {
            Mode::Unavailable
        }
    }

    pub(super) fn manual_identity(&self) -> Option<Arc<ServerIdentity>> {
        match &self.mode {
            Mode::Managed(identity) => identity.clone().filter(|id| !id.push_only()),
            _ => None,
        }
    }

    // Session requests must not block behind the writer draining that session.
    pub(crate) fn try_identity(&self) -> Option<RwLockReadGuard<'_, Option<Arc<ServerIdentity>>>> {
        Some(RwLockReadGuard::map(self.runtime.try_read().ok()?, |r| &r.identity))
    }

    pub(crate) async fn identity(&self) -> RwLockReadGuard<'_, Option<Arc<ServerIdentity>>> {
        RwLockReadGuard::map(self.runtime.read().await, |r| &r.identity)
    }

    pub(crate) async fn start(&self, app: &Arc<App>) {
        let mut runtime = self.runtime.write().await;
        if runtime.started {
            return;
        }
        runtime.started = true;
        runtime.root = Arc::downgrade(app);
        match &self.mode {
            Mode::Managed(Some(identity)) => runtime.launch(app, identity.clone()),
            Mode::Interactive { .. } => self.restore(&mut runtime, app).await,
            _ => (),
        }
    }

    // Read the durable policy again under the writer lock: an intervening
    // opt-out or origin change must win over the deferred setup task.
    pub(crate) async fn activate_setup(&self) {
        let mut runtime = self.runtime.write().await;
        if runtime.identity.is_none()
            && let Ok(app) = runtime.app()
        {
            self.restore(&mut runtime, &app).await;
        }
    }

    async fn restore(&self, runtime: &mut Runtime, app: &Arc<App>) {
        let Mode::Interactive { origin } = &self.mode else { return };
        let Ok(saved) = app.store.connect_settings().await else {
            tracing::warn!("Connect disabled: cannot verify stored consent");
            return;
        };
        let origin = if saved.custom_origin { saved.origin.as_deref().unwrap_or_default() } else { origin };
        if valid_origin(origin) && saved.enabled_for(origin) {
            self.activate(
                runtime,
                app,
                origin,
                saved.remote_access_enabled,
                saved.mobile_notifications_enabled,
            )
            .await;
        }
    }

    async fn activate(
        &self,
        runtime: &mut Runtime,
        app: &Arc<App>,
        origin: &str,
        remote: bool,
        mobile: bool,
    ) {
        let Some(vault) = &self.system_vault else { return };
        let Ok(identity) =
            super::startup::startup_with_vault(&app.store.db.pool, vault, origin, remote, mobile).await
        else {
            tracing::warn!("Connect disabled: check persistent system keys and stored identity");
            return;
        };
        #[cfg(test)]
        {
            let Some(port) = self.loopback else { return };
            identity.registration.as_ref().unwrap().loopback_port.set(port).unwrap();
        }
        runtime.launch(app, Arc::new(identity));
    }

    pub(crate) async fn shutdown(&self) {
        let mut runtime = self.runtime.write().await;
        runtime.root = Weak::new();
        runtime.stop().await;
    }

    // Called under the generation lease; do not re-enter the runtime lock.
    pub(crate) async fn notification_reason(
        &self,
        store: &crate::store::Store,
        identity: Option<&ServerIdentity>,
    ) -> Result<NotificationReason> {
        if !push_supported() {
            return Ok(NotificationReason::Unsupported);
        }
        let opted_in = match (&self.mode, identity) {
            (Mode::Managed(_), _) => self.managed_mobile,
            (_, Some(id)) => id.mobile_enabled(),
            (Mode::Interactive { .. }, None) => store.connect_settings().await?.mobile_notifications_enabled,
            (Mode::Unavailable, None) => false,
        };
        anyhow::ensure!(!opted_in, "Connect push not ready");
        Ok(NotificationReason::DisabledByAdmin)
    }

    pub(crate) async fn capabilities(&self) -> ConnectCapabilities {
        let runtime = self.runtime.read().await;
        let Some(identity) = &runtime.identity else { return ConnectCapabilities::default() };
        ConnectCapabilities {
            remote_access_enabled: identity.relay_origin().is_some(),
            mobile_notifications_enabled: identity.post_pair_push_enabled(),
        }
    }

    pub(crate) async fn settings(&self) -> Result<ConnectSettings> {
        let runtime = self.runtime.read().await;
        let (state, remote, mobile) = match &self.mode {
            Mode::Unavailable => (State::Unavailable, false, false),
            Mode::Managed(identity) => (
                State::Managed,
                identity.as_ref().is_some_and(|id| !id.push_only()),
                identity.as_ref().is_some_and(|id| id.mobile_enabled()),
            ),
            Mode::Interactive { origin } => {
                let app = runtime.app()?;
                let saved = app.store.connect_settings().await?;
                let origin = if saved.custom_origin {
                    saved
                        .origin
                        .as_deref()
                        .filter(|s| valid_origin(s))
                        .ok_or_else(|| anyhow!("invalid stored service origin"))?
                } else {
                    origin
                };
                let valid = saved.enabled_for(origin);
                return Ok(runtime.view(
                    origin,
                    valid && saved.remote_access_enabled,
                    saved.revision,
                    valid && saved.mobile_notifications_enabled,
                ));
            }
        };
        Ok(ConnectSettings {
            state,
            enabled: remote || mobile,
            remote_access_enabled: remote,
            mobile_notifications_enabled: mobile,
            revision: 0,
            origin: None,
            default_origin: None,
            push_supported: false,
        })
    }

    #[cfg(test)]
    pub(crate) async fn update(
        self: &Arc<Self>,
        enabled: bool,
        revision: i64,
        origin: String,
        policy: i64,
        actor: (Uuid, Uuid),
    ) -> Result<Option<ConnectSettings>> {
        self.update_mode(enabled, revision, origin, policy, actor, false).await
    }

    pub(crate) async fn update_mode(
        self: &Arc<Self>,
        remote: bool,
        revision: i64,
        origin: String,
        policy: i64,
        actor: (Uuid, Uuid),
        mobile: bool,
    ) -> Result<Option<ConnectSettings>> {
        if mobile && !push_supported() {
            return Ok(None);
        }
        if revision < 0 || revision == i64::MAX || policy != POLICY || !valid_origin(&origin) {
            return Ok(None);
        }
        // Do not strand a committed change or detach workers on HTTP cancellation.
        let controller = self.clone();
        tokio::spawn(async move { controller.transition(remote, revision, actor, mobile, &origin).await })
            .await?
    }

    pub(crate) async fn change_origin(
        &self,
        revision: i64,
        origin: &str,
        actor: (Uuid, Uuid),
    ) -> Result<Option<ConnectSettings>> {
        let Mode::Interactive { origin: default } = &self.mode else { return Ok(None) };
        if !valid_origin(origin) || origin.ends_with('/') || !(0..i64::MAX).contains(&revision) {
            return Ok(None);
        }
        let mut runtime = self.runtime.write().await;
        let app = runtime.app()?;
        let saved = app.store.connect_settings().await?;
        if saved.revision != revision || saved.origin.as_deref().unwrap_or(default) == origin {
            return Ok(None);
        }
        let central = runtime.identity.as_ref().and_then(|id| id.registration.clone());
        let _lease = match &central {
            Some(c) => Some(c.enrollment.write().await),
            None => None,
        };
        if !app.store.change_connect_origin(revision, origin, actor).await? {
            return Ok(None);
        }
        runtime.stop().await;
        Ok(Some(runtime.view(origin, false, revision + 1, false)))
    }

    async fn transition(
        &self,
        remote: bool,
        revision: i64,
        actor: (Uuid, Uuid),
        mobile: bool,
        reviewed: &str,
    ) -> Result<Option<ConnectSettings>> {
        let Mode::Interactive { origin } = &self.mode else { return Ok(None) };
        let mut runtime = self.runtime.write().await;
        let app = runtime.app()?;
        let saved = app.store.connect_settings().await?;
        let origin = if saved.custom_origin { saved.origin.as_deref().unwrap_or_default() } else { origin };
        if saved.revision != revision || reviewed != origin {
            return Ok(None);
        }
        let central = runtime.identity.as_ref().and_then(|id| id.registration.clone());
        let _lease = match &central {
            Some(c) => Some(c.enrollment.write().await),
            None => None,
        };
        // Recheck the administrator and revision in the same transaction that
        // invalidates invitations. Only an authorized commit can stop workers.
        if !app.store.save_connect_mode(remote, revision, origin, POLICY, actor, mobile).await? {
            return Ok(None);
        }
        if !remote && !mobile {
            runtime.stop().await;
        } else if !saved.enabled_for(origin) {
            self.activate(&mut runtime, &app, origin, remote, mobile).await;
        } else if let (Some(central), Some(workers)) = (&central, &runtime.workers) {
            workers
                .configure(
                    central,
                    ConnectCapabilities {
                        remote_access_enabled: remote,
                        mobile_notifications_enabled: mobile,
                    },
                )
                .await;
        }
        Ok(Some(runtime.view(origin, remote, revision + 1, mobile)))
    }
}

impl Runtime {
    fn app(&self) -> Result<Arc<App>> {
        self.root.upgrade().ok_or_else(|| anyhow!("Connect unavailable"))
    }

    fn launch(&mut self, app: &Arc<App>, identity: Arc<ServerIdentity>) {
        self.workers = registration::start_workers(app, identity.clone());
        self.identity = Some(identity);
    }

    async fn stop(&mut self) {
        if let Some(identity) = self.identity.take()
            && let Some(central) = &identity.registration
        {
            central.set_features(ConnectCapabilities::default());
        }
        if let Some(workers) = self.workers.take() {
            workers.shutdown().await;
        }
    }

    fn view(&self, origin: &str, remote: bool, revision: i64, mobile: bool) -> ConnectSettings {
        let enabled = remote || mobile;
        let state = if !enabled {
            State::Disabled
        } else if self.workers.as_ref().is_none_or(registration::Workers::finished) {
            State::Failed
        } else if self.identity.as_ref().is_some_and(|id| id.active_relay().is_some()) {
            State::Active
        } else {
            State::Starting
        };
        ConnectSettings {
            state,
            enabled,
            revision,
            origin: Some(origin.to_owned()),
            default_origin: Some(default_origin().to_owned()),
            remote_access_enabled: remote,
            mobile_notifications_enabled: mobile,
            push_supported: push_supported(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_app::TestApp;
    use axum::{
        Router,
        http::{Method, StatusCode},
        routing::any,
    };
    use tokio::{
        sync::{mpsc, oneshot},
        time::{Duration, timeout},
    };

    const ORIGIN: &str = "https://central.example.invalid";

    fn interactive(vault: &vault::Vault, port: u16) -> Arc<Controller> {
        Arc::new(Controller {
            mode: Controller::interactive_mode(ORIGIN),
            system_vault: Some(vault.clone()),
            loopback: Some(port),
            ..Default::default()
        })
    }

    async fn wait(controller: &Controller, state: State) -> Result<()> {
        timeout(Duration::from_secs(5), async {
            while controller.settings().await?.state != state {
                tokio::task::yield_now().await;
            }
            Ok(())
        })
        .await?
    }

    #[tokio::test]
    async fn setup_consent_is_atomic_and_switching_provider_retires_credentials() -> Result<()> {
        use axum::{
            body::{Body, to_bytes},
            handler::Handler,
            http::Request,
            routing::any_service,
        };
        use serde_json::{Value, json};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let port = listener.local_addr()?.port();
        let (tx, mut rx) = mpsc::unbounded_channel();
        let service = Router::new().route(
            "/v1/registrations/{server}",
            any(move |method: Method, uri: axum::http::Uri| {
                let tx = tx.clone();
                async move {
                    let _ = tx.send((method, uri.path().to_owned()));
                    StatusCode::NO_CONTENT
                }
            }),
        );
        let server = tokio::spawn(async move { axum::serve(listener, service).await.unwrap() });
        for opt_in in [false, true] {
            let test = TestApp::external_setup(port).await?;
            let controller = &test.root.args.connect;
            controller.start(&test.root).await;
            let api = crate::api::router(test.root.clone());
            let send = |method: &str, path: &str, body: Value, bearer: Option<&str>| {
                let mut req =
                    Request::builder().method(method).uri(path).header("content-type", "application/json");
                if let Some(credential) = bearer {
                    req = req.header("authorization", format!("Bearer {credential}"));
                }
                any_service(api.clone()).call(req.body(Body::from(body.to_string())).unwrap(), ())
            };
            let status = send("GET", "/api/status", Value::Null, None).await;
            let info: Value = serde_json::from_slice(&to_bytes(status.into_body(), 131072).await?)?;
            assert_eq!(info["setup_connect_origin"], OFFICIAL);
            assert_eq!(info["setup_mobile_supported"], true);
            let setup = |origin: &str| json!({"setup_code":"TEST","device_name":"laptop","email":"demo@example.invalid","password":"synthetic-password","external_services":{"remote_access_enabled":opt_in,"mobile_notifications_enabled":opt_in,"origin":origin,"policy":1}});
            assert_eq!(send("POST", "/api/setup", setup(ORIGIN), None).await.status(), 400);
            assert_eq!(controller.settings().await?.revision, 0);
            assert!(test.root.vault.with_connect_keys(false, |_, _| Ok(())).await.is_err());
            assert!(rx.try_recv().is_err());
            let response = send("POST", "/api/setup", setup(OFFICIAL), None).await;
            assert_eq!(response.status(), 200);
            let account: Value = serde_json::from_slice(&to_bytes(response.into_body(), 8192).await?)?;
            let token = account["token"].as_str().unwrap();
            let intent = controller.settings().await?;
            assert_eq!((intent.revision, intent.enabled), (1, opt_in));
            assert_eq!(send("POST", "/api/setup", setup(OFFICIAL), None).await.status(), 409);
            if !opt_in {
                controller.activate_setup().await;
                assert!(rx.try_recv().is_err() && controller.identity().await.is_none());
                assert!(test.root.vault.with_connect_keys(false, |_, _| Ok(())).await.is_err());
            } else {
                wait(controller, State::Active).await?;
                let (method, first) = rx.recv().await.unwrap();
                assert_eq!(method, Method::PUT);
                assert!(controller.capabilities().await.mobile_notifications_enabled);
                let change = |revision, origin: &str| {
                    send(
                        "PUT",
                        "/api/connect/origin",
                        json!({"origin":origin,"revision":revision,"policy":1}),
                        Some(token),
                    )
                };
                assert_eq!(change(0, ORIGIN).await.status(), 409);
                assert_eq!(change(1, "http://invalid.test").await.status(), 400);
                assert_eq!(change(1, ORIGIN).await.status(), 200);
                let next = controller.settings().await?;
                assert_eq!(next.origin.as_deref(), Some(ORIGIN));
                assert!(!next.enabled);
                assert!(controller.identity().await.is_none() && rx.try_recv().is_err());
                let actor = test.root.store.resolve(token).await?.unwrap();
                assert!(
                    controller
                        .update(true, 2, OFFICIAL.into(), POLICY, (actor.owner, actor.id))
                        .await?
                        .is_none()
                );
                assert!(
                    controller
                        .update(true, 2, ORIGIN.into(), POLICY, (actor.owner, actor.id))
                        .await?
                        .is_some()
                );
                wait(controller, State::Active).await?;
                let (method, second) = rx.recv().await.unwrap();
                assert_eq!(method, Method::PUT);
                assert_ne!(first, second);
                assert!(!controller.capabilities().await.mobile_notifications_enabled);
            }
            controller.shutdown().await;
        }
        server.abort();
        Ok(())
    }

    #[tokio::test]
    async fn deployment_gates_are_read_only() -> Result<()> {
        for mode in [
            Controller::interactive_mode(""),
            Controller::interactive_mode("http://central.invalid"),
            Controller::interactive_mode("https://central.invalid/path"),
            Mode::Managed(None),
        ] {
            let controller = Arc::new(Controller { mode, ..Default::default() });
            let view = controller.settings().await?;
            assert!(matches!(view.state, State::Unavailable | State::Managed));
            assert!(!view.enabled && view.origin.is_none());
            assert!(
                controller
                    .update(true, 0, ORIGIN.into(), POLICY, (Uuid::nil(), Uuid::nil()))
                    .await?
                    .is_none()
            );
        }
        Ok(())
    }

    #[tokio::test]
    async fn startup_rejects_mismatched_consent_before_key_creation() -> Result<()> {
        let test = TestApp::on_disk(None).await?;
        let store = &test.root.store;
        let actor = (store.db.owner, store.create_session("desktop", None).await?.0.id);
        assert!(store.save_connect_settings(true, 0, "https://previous.invalid", POLICY, actor).await?);
        let controller = interactive(&test.root.vault, 1);
        controller.start(&test.root).await;
        assert_eq!(controller.settings().await?.state, State::Disabled);
        assert!(
            controller.update(true, 1, "https://previous.invalid".into(), POLICY, actor).await?.is_none()
        );
        assert!(controller.update(true, 1, ORIGIN.into(), POLICY + 1, actor).await?.is_none());
        assert!(controller.identity().await.is_none());
        assert!(test.root.vault.with_connect_keys(false, |_, _| Ok(())).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn direct_push_handoff_survives_independent_transitions_and_logout() -> Result<()> {
        use axum::{
            Json,
            body::{Body, to_bytes},
            handler::Handler,
            http::Request,
            routing::any_service,
        };
        use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
        use rsa::{Oaep, RsaPrivateKey, pkcs1::EncodeRsaPublicKey};
        use serde_json::{Value, json};
        let test = TestApp::on_disk(None).await?;
        let root = &test.root;
        let store = &root.store;
        sqlx::query("UPDATE accounts SET status='active'").execute(&store.db.pool).await?;
        let (actor, token) = store.create_session("phone", None).await?;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let port = listener.local_addr()?.port();
        let (tx, mut rx) = mpsc::unbounded_channel();
        let router = Router::new()
            .route("/v1/registrations/{server}", axum::routing::put(|| async { StatusCode::NO_CONTENT }))
            .route(
                "/v2/push/{server}/{device}/registration",
                axum::routing::put(|Json(payload): Json<Value>| async move {
                    assert!(payload["provider"] == "fcm" && payload["token"] == "synthetic");
                    (
                        StatusCode::CREATED,
                        Json(json!({"ticket":"synthetic-ticket","expiresAt":crate::store::now()+600})),
                    )
                })
                .delete(|| async { StatusCode::NO_CONTENT }),
            )
            .fallback(move || {
                let _ = tx.send(());
                async { StatusCode::NOT_FOUND }
            });
        let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        let local = interactive(&test.root.vault, port);
        local.start(root).await;
        local.update_mode(false, 0, ORIGIN.into(), POLICY, (actor.owner, actor.id), true).await?.unwrap();
        wait(&local, State::Active).await?;
        // Route the TestApp through the same identity as the opted-in controller.
        let identity = local.identity().await.clone().unwrap();
        let api = crate::api::router(root.clone());
        let request = |method: &str, body: String| {
            let req = Request::builder()
                .uri("/api/connect/notifications")
                .method(method)
                .header("authorization", format!("Bearer {token}"))
                .header("content-type", "application/json")
                .body(Body::from(body))
                .unwrap();
            any_service(api.clone()).call(req, ())
        };
        let get = || async {
            let r = request("GET", String::new()).await;
            assert_eq!(r.status(), 200);
            serde_json::from_slice::<Value>(&to_bytes(r.into_body(), 2048).await.unwrap()).unwrap()
        };
        let mut offline = (*identity).clone();
        offline.protection = None;
        root.args.connect.runtime.write().await.identity = Some(Arc::new(offline));
        assert_eq!(request("GET", String::new()).await.status(), 503);
        root.args.connect.runtime.write().await.identity = Some(identity.clone());
        let before = get().await;
        assert!(before["available"] == true && before["pending"] == false && before["device_id"].is_null());
        let private = RsaPrivateKey::new(&mut rand::rngs::OsRng, 2048)?;
        let public = URL_SAFE_NO_PAD.encode(private.to_public_key().to_pkcs1_der()?.as_bytes());
        let put=json!({"provider":"fcm","token":"synthetic","public_key":public,"previous":null,"consent":"push-v2"}).to_string();
        let r = request("PUT", put.clone()).await;
        assert_eq!(r.status(), 201);
        let receipt: Value = serde_json::from_slice(&to_bytes(r.into_body(), 2048).await?)?;
        let device: Uuid = serde_json::from_value(receipt["device_id"].clone())?;
        let wrapped = URL_SAFE_NO_PAD.decode(receipt["wrapped_key"].as_str().unwrap())?;
        let bytes = private.decrypt(Oaep::new::<sha2::Sha256>(), &wrapped)?;
        assert_eq!(bytes.len(), 96);
        for (slot, id) in
            bytes.as_chunks::<16>().0.iter().zip([identity.server_id, actor.owner, actor.id, device])
        {
            assert!(slot == id.as_bytes());
        }
        assert_eq!(get().await["device_id"], receipt["device_id"]);
        let admin = (actor.owner, actor.id);
        let change =
            |remote, mobile, rev| local.update_mode(remote, rev, ORIGIN.into(), POLICY, admin, mobile);
        let both = change(true, true, 1).await?.unwrap();
        assert!(both.enabled && both.remote_access_enabled && both.mobile_notifications_enabled);
        let relay = identity.active_relay().unwrap();
        let (live, mut dropped) = oneshot::channel::<()>();
        assert!(relay.spawn(async move {
            let _live = live;
            std::future::pending::<()>().await;
        }));
        let qr = store.issue_connect_invite(actor.id, crate::store::now() + 120, false, true).await?.unwrap();
        let combined =
            store.issue_connect_invite(actor.id, crate::store::now() + 120, true, true).await?.unwrap();
        // Race two writes with the same revision, including a pending pairing handoff.
        let lease = identity.registration.as_ref().unwrap().enrollment.read().await;
        let race = async { tokio::try_join!(change(true, false, 2), change(true, false, 2)) };
        tokio::pin!(race);
        assert!(futures::poll!(&mut race).is_pending());
        drop(lease);
        let (a, b) = timeout(Duration::from_secs(5), race).await??;
        assert_ne!(a.is_some(), b.is_some());
        assert_eq!(
            local.capabilities().await,
            ConnectCapabilities { remote_access_enabled: true, mobile_notifications_enabled: false }
        );
        assert!(!identity.registration_allows_push() && identity.push_relay().is_none());
        assert!(identity.relay_origin().is_some());
        assert_eq!(dropped.try_recv(), Err(oneshot::error::TryRecvError::Empty));
        assert!(store.connect_invite(actor.id, qr.id).await?.is_some());
        assert!(store.connect_invite(actor.id, combined.id).await?.is_none());
        assert_eq!(get().await, json!({"available":false,"reason":"disabled_by_admin"}));
        assert_eq!(request("PUT", put.clone()).await.status(), 404);
        change(true, true, 3).await?.unwrap();
        assert_eq!(get().await["device_id"], receipt["device_id"]);
        assert_eq!(dropped.try_recv(), Err(oneshot::error::TryRecvError::Empty));
        let only = change(false, true, 4).await?.unwrap();
        assert!(only.enabled && !only.remote_access_enabled && only.mobile_notifications_enabled);
        assert_eq!(
            local.capabilities().await,
            ConnectCapabilities { remote_access_enabled: false, mobile_notifications_enabled: true }
        );
        assert_eq!(dropped.try_recv(), Err(oneshot::error::TryRecvError::Closed));
        assert!(store.connect_invite(actor.id, qr.id).await?.is_none());
        assert!(Arc::ptr_eq(&identity, local.identity().await.as_ref().unwrap()));
        assert!(identity.relay_origin().is_none() && !relay.spawn(async {}));
        assert_eq!(get().await["device_id"], receipt["device_id"]);
        assert_eq!(request("PUT", put).await.status(), 409);
        assert_eq!(request("DELETE", String::new()).await.status(), 204);
        assert!(get().await["device_id"].is_null());
        assert_eq!(store.resolve(&token).await?.unwrap().id, actor.id);
        assert!(store.connect_devices(actor.id).await?.is_empty());
        assert!(store.active_connect_remotes(identity.server_id).await?.is_empty());
        store.delete_session(actor.id).await?;
        assert_eq!(request("GET", String::new()).await.status(), 401);
        local.shutdown().await;
        assert!(rx.try_recv().is_err());
        server.abort();
        Ok(())
    }

    #[tokio::test]
    async fn push_only_is_not_remote_consent_even_after_restart() -> Result<()> {
        let test = TestApp::on_disk(None).await?;
        let root = &test.root;
        let store = &root.store;
        let actor = (store.db.owner, store.create_session("admin", None).await?.0.id);
        let phone = store.create_session("Android", None).await?.0.id;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let port = listener.local_addr()?.port();
        let (tx, mut rx) = mpsc::unbounded_channel();
        let router = Router::new().route(
            "/v1/registrations/{id}",
            any(move |method: Method| {
                let tx = tx.clone();
                async move {
                    let _ = tx.send(method);
                    StatusCode::NO_CONTENT
                }
            }),
        );
        let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        for method in [Method::PUT, Method::HEAD] {
            let controller = interactive(&test.root.vault, port);
            controller.start(root).await;
            if method == Method::PUT {
                assert!(rx.try_recv().is_err());
                assert!(
                    controller
                        .update_mode(false, 0, ORIGIN.into(), POLICY, actor, true)
                        .await?
                        .unwrap()
                        .mobile_notifications_enabled
                );
            }
            wait(&controller, State::Active).await?;
            assert_eq!(rx.recv().await, Some(method));
            let before = controller.settings().await?;
            assert!(
                controller.update(true, before.revision - 1, ORIGIN.into(), POLICY, actor).await?.is_none()
            );
            assert_eq!(controller.settings().await?.revision, before.revision);
            let id = controller.try_identity().unwrap().clone().unwrap();
            assert!(id.push_only() && id.post_pair_push_enabled());
            assert!(controller.manual_identity().is_none() && id.relay_origin().is_none());
            assert!(!id.start_remote(store, Uuid::new_v4(), crate::store::now() + 60, false).await);
            assert!(controller.settings().await?.mobile_notifications_enabled);
            assert!(store.active_connect_remotes(id.server_id).await?.is_empty());
            assert!(store.connect_devices(phone).await?.is_empty());
            assert!(rx.try_recv().is_err());
            controller.shutdown().await;
        }
        server.abort();
        Ok(())
    }

    #[tokio::test]
    async fn consent_before_registration_drain_and_restart_without_regrant() -> Result<()> {
        let test = TestApp::on_disk(None).await?;
        let root = &test.root;
        let store = &root.store;
        let actor = (store.db.owner, store.create_session("desktop", None).await?.0.id);
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let port = listener.local_addr()?.port();
        let (tx, mut rx) = mpsc::unbounded_channel();
        let db = store.clone();
        let router = Router::new().route(
            "/v1/registrations/{id}",
            any(move |method: Method| {
                let tx = tx.clone();
                let db = db.clone();
                async move {
                    let saved = db.connect_settings().await.unwrap();
                    assert!(saved.enabled_for(ORIGIN));
                    let (release, done) = oneshot::channel();
                    tx.send((method, saved.revision, release)).unwrap();
                    done.await.unwrap_or(StatusCode::SERVICE_UNAVAILABLE)
                }
            }),
        );
        let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        let controller = interactive(&test.root.vault, port);
        controller.start(root).await;
        assert_eq!(controller.settings().await?.state, State::Disabled);
        assert!(test.root.vault.with_connect_keys(false, |_, _| Ok(())).await.is_err());
        let enable = || controller.update(true, 0, ORIGIN.into(), POLICY, actor);
        let (a, b) = tokio::join!(enable(), enable());
        assert_ne!(a?.is_some(), b?.is_some());
        let (method, revision, release) = timeout(Duration::from_secs(5), rx.recv()).await?.unwrap();
        assert_eq!((method, revision), (Method::PUT, 1));
        assert_eq!(controller.settings().await?.state, State::Starting);
        release.send(StatusCode::NO_CONTENT).unwrap();
        wait(&controller, State::Active).await?;
        let identity = controller.identity().await.clone().unwrap();
        assert!(identity.direct_url.is_none() && controller.manual_identity().is_none());
        assert!(!identity.registration_allows_push());
        let relay = identity.active_relay().unwrap();
        let (live, mut dropped) = oneshot::channel::<()>();
        assert!(relay.spawn(async move {
            let _live = live;
            std::future::pending::<()>().await;
        }));
        assert!(
            controller.update(false, 1, ORIGIN.into(), POLICY, (actor.0, Uuid::new_v4())).await?.is_none()
        );
        assert!(controller.update(false, 0, ORIGIN.into(), POLICY, actor).await?.is_none());
        assert_eq!(controller.settings().await?.state, State::Active);
        let lease = controller.identity().await;
        let stop = controller.update(false, 1, ORIGIN.into(), POLICY, actor);
        tokio::pin!(stop);
        assert!(futures::poll!(&mut stop).is_pending());
        drop(lease);
        assert_eq!(timeout(Duration::from_secs(5), stop).await??.unwrap().state, State::Disabled);
        assert_eq!(dropped.try_recv(), Err(oneshot::error::TryRecvError::Closed));
        assert!(!relay.spawn(async {}));
        assert!(controller.identity().await.is_none());
        test.root.vault.with_connect_keys(false, |_, _| Ok(())).await?;
        controller.shutdown().await;
        let restored = interactive(&test.root.vault, port);
        restored.start(root).await;
        assert_eq!(restored.settings().await?.state, State::Disabled);
        restored.update(true, 2, ORIGIN.into(), POLICY, actor).await?.unwrap();
        let (method, revision, release) = timeout(Duration::from_secs(5), rx.recv()).await?.unwrap();
        assert_eq!((method, revision), (Method::HEAD, 3));
        assert_eq!(restored.identity().await.as_ref().unwrap().server_id, identity.server_id);
        release.send(StatusCode::UNAUTHORIZED).unwrap();
        wait(&restored, State::Failed).await?;
        restored.shutdown().await;
        let resumed = interactive(&test.root.vault, port);
        resumed.start(root).await;
        let (method, revision, _blocked) = timeout(Duration::from_secs(5), rx.recv()).await?.unwrap();
        assert_eq!((method, revision), (Method::HEAD, 3));
        let changed = resumed.update_mode(true, 3, ORIGIN.into(), POLICY, actor, true);
        let view = timeout(Duration::from_secs(5), changed).await??.unwrap();
        assert_eq!(view.state, State::Starting);
        assert!(view.remote_access_enabled && view.mobile_notifications_enabled);
        assert!(rx.try_recv().is_err());
        let stop = resumed.update(false, 4, ORIGIN.into(), POLICY, actor);
        timeout(Duration::from_secs(5), stop).await??.unwrap();
        assert!(resumed.identity().await.is_none());
        resumed.shutdown().await;
        server.abort();
        Ok(())
    }
}
