//! Connection drafts: authenticate and list models first, save afterwards.
//!
//! A draft is bound to its owner and session (or setup attempt), single use
//! and short-lived. Its credential is sealed in Vault as an unlisted draft;
//! core only keeps the ID. A saved connection never changes before a draft is
//! applied, and a credential in use by one is never discarded.
use super::*;
use crate::{
    llm::{Discovered, ListError},
    store::{Config, Connections, Endpoint, Provider, preset, valid_model},
};
use reqwest::header::{HeaderName, HeaderValue};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap},
    sync::Mutex,
    time::Instant,
};
use unum_proto::{
    client::{
        AccountStart, AccountStarted, CheckConnection, CheckedConnection, ConnectionErrorCode, DefaultModel,
        LlmConnection, LlmKind, ModelListing, SetupAccess,
    },
    vault::SecretKind,
};

const TTL: Duration = Duration::from_secs(600);
const MAX_PER_OWNER: usize = 8;
const LIST_TIMEOUT: Duration = Duration::from_secs(20);

pub(super) fn invalid(message: &str) -> ApiError {
    ApiError::new(StatusCode::BAD_REQUEST, message).code(ConnectionErrorCode::Invalid)
}
pub(super) fn missing() -> ApiError {
    ApiError::new(StatusCode::NOT_FOUND, "unknown provider").code(ConnectionErrorCode::Invalid)
}
pub(super) fn expired() -> ApiError {
    ApiError::new(StatusCode::GONE, "This connection check expired. Connect again.")
        .code(ConnectionErrorCode::DraftExpired)
}
fn sign_in_failed() -> ApiError {
    ApiError::new(StatusCode::BAD_REQUEST, "Sign-in failed. Open the sign-in page again.")
        .code(ConnectionErrorCode::SignInFailed)
}

/// Not 401: that status means the Unum session itself is no longer valid.
pub(super) fn list_error(error: ListError, account: bool) -> ApiError {
    match error {
        ListError::SignIn | ListError::KeyRejected if account => sign_in_failed(),
        ListError::SignIn | ListError::KeyRejected => {
            ApiError::new(StatusCode::BAD_REQUEST, "The API key was rejected. Check the key.")
                .code(ConnectionErrorCode::KeyRejected)
        }
        ListError::Unreachable => {
            ApiError::new(StatusCode::BAD_GATEWAY, "Could not reach the provider. Try again.")
                .code(ConnectionErrorCode::Unreachable)
        }
        ListError::Unsupported => invalid("The provider does not list its models."),
        ListError::Refused(status) => invalid(&format!("The provider refused the request ({status}).")),
    }
}

pub(crate) struct Draft {
    id: Uuid,
    owner: Uuid,
    access: Uuid,
    /// The connection this replaces, as it was when checked.
    previous: Option<Provider>,
    pub(super) provider: Provider,
    /// The Vault draft; None when the saved credential is kept.
    fresh: Option<Uuid>,
    models: Vec<Discovered>,
    created: Instant,
}

impl Draft {
    fn usable(&self, owner: Uuid, access: Uuid) -> bool {
        self.owner == owner && self.access == access && self.created.elapsed() < TTL
    }
}

#[derive(Default)]
pub(crate) struct Drafts(Mutex<HashMap<Uuid, Draft>>);

impl Drafts {
    /// Returns the drafts this one displaces.
    fn insert(&self, draft: Draft) -> Vec<Draft> {
        let target = |d: &Draft| (d.owner, d.access, d.previous.as_ref().map(|p| p.id));
        let mut all = self.0.lock().unwrap();
        let mut displaced: Vec<_> =
            all.extract_if(|_, d| target(d) == target(&draft)).map(|(_, d)| d).collect();
        while all.values().filter(|d| d.owner == draft.owner).count() >= MAX_PER_OWNER {
            let oldest = all.values().filter(|d| d.owner == draft.owner).min_by_key(|d| d.created);
            let Some(id) = oldest.map(|d| d.id) else { break };
            displaced.extend(all.remove(&id));
        }
        all.insert(draft.id, draft);
        displaced
    }

    /// Whoever takes a draft owns its credential: restore, commit or release it.
    pub(super) fn take(&self, id: Uuid, owner: Uuid, access: Uuid) -> Result<Draft, ApiError> {
        let mut all = self.0.lock().unwrap();
        let usable = all.get(&id).is_some_and(|d| d.usable(owner, access));
        usable.then(|| all.remove(&id)).flatten().ok_or_else(expired)
    }

    fn get(&self, id: Uuid, owner: Uuid, access: Uuid) -> Result<Provider, ApiError> {
        let all = self.0.lock().unwrap();
        all.get(&id).filter(|d| d.usable(owner, access)).map(|d| d.provider.clone()).ok_or_else(expired)
    }

    pub(super) fn restore(&self, draft: Option<Draft>) {
        if let Some(draft) = draft {
            self.0.lock().unwrap().insert(draft.id, draft);
        }
    }

    fn drain(&self, remove: impl Fn(&Draft) -> bool) -> Vec<Draft> {
        self.0.lock().unwrap().extract_if(|_, d| remove(d)).map(|(_, d)| d).collect()
    }

    /// Discards abandoned drafts of every account.
    pub(crate) async fn expire(&self, store: &Store, vault: &::vault::Vault) {
        release(store, vault, self.drain(|d| d.created.elapsed() >= TTL)).await;
    }

    pub(super) async fn clear(&self, app: &UserScope) {
        release(&app.store, &app.vault, self.drain(|d| d.owner == app.owner)).await;
    }

    #[cfg(test)]
    fn age(&self, by: Duration) {
        for draft in self.0.lock().unwrap().values_mut() {
            draft.created -= by;
        }
    }
}

async fn release(store: &Store, vault: &::vault::Vault, drafts: Vec<Draft>) {
    for draft in drafts {
        if let Some(id) = draft.fresh {
            settle(&store.scoped(draft.owner), &vault.scoped(draft.owner), id).await;
        }
    }
}

/// Discards a draft credential, or keeps it if a connection was saved with it.
async fn settle(store: &Store, vault: &::vault::Vault, id: Uuid) {
    let result = match store.llm().await {
        Ok(c) => match c.providers.iter().find(|p| p.credential == Some(id)) {
            Some(p) => vault.promote_draft(id, &secret_name(p)).await,
            None => vault.discard_draft(id).await,
        },
        // Undecidable now. The next start tries again.
        Err(_) => Ok(false),
    };
    if !matches!(result, Ok(true)) {
        warn!(%id, "could not settle an unsaved LLM credential");
    }
}

/// Drafts do not survive a restart, so none of their credentials is reachable.
pub(crate) async fn recover(store: &Store, vault: &::vault::Vault) -> anyhow::Result<()> {
    for (owner, id) in vault.drafts().await? {
        settle(&store.scoped(owner), &vault.scoped(owner), id).await;
    }
    Ok(())
}

fn secret_name(p: &Provider) -> String {
    format!("LLM: {}", p.name)
}

/// After the connection was saved.
pub(super) async fn commit(app: &UserScope, draft: Draft, saved: &Provider) {
    if let Some(id) = draft.fresh
        && !matches!(app.vault.promote_draft(id, &secret_name(saved)).await, Ok(true))
    {
        warn!(%id, "could not finish saving an LLM credential; the next start will");
    }
    // A concurrent edit or the same PATCH can change the version after discovery.
    record(app, &draft.provider, &draft.models).await;
}

/// Discovery metadata is a hint; failure to persist it must not fail the request.
pub(super) async fn record(app: &UserScope, p: &Provider, models: &[Discovered]) {
    let limits: Vec<_> = models.iter().map(|m| (p.window_key(&m.id), m.window, m.input, m.output)).collect();
    let _ = app.models.record_limits(limits).await;
    let efforts: Vec<_> = models.iter().map(|m| (p.window_key(&m.id), m.efforts.clone())).collect();
    let _ = app.models.record_efforts(efforts).await;
}

pub(super) async fn discover(app: &UserScope, p: &Provider) -> Result<Vec<Discovered>, ListError> {
    let client = LlmClient::provider(p, &app.vault, Uuid::new_v4());
    tokio::time::timeout(LIST_TIMEOUT, client.models()).await.unwrap_or(Err(ListError::Unreachable))
}

/// Finishes even if the client disconnects, so no credential is left behind.
pub(super) async fn detached<T: Send + 'static>(
    work: impl Future<Output = Result<T, ApiError>> + Send + 'static,
) -> Result<T, ApiError> {
    tokio::spawn(work)
        .await
        .unwrap_or_else(|_| Err(ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "connection failed")))
}

/// Identifies one setup attempt the way a session ID identifies a session.
pub(super) fn setup_access(ticket: Option<&str>) -> Uuid {
    use sha2::{Digest, Sha256};
    let hash = Sha256::digest(format!("unum-setup\0{}", ticket.unwrap_or_default()));
    Uuid::from_slice(&hash[..16]).expect("16 bytes")
}

/// A session, or a valid setup attempt while the server is unconfigured.
async fn access(
    app: &UserScope,
    authed: Option<Authed>,
    setup: Option<&SetupAccess>,
) -> Result<Uuid, ApiError> {
    match (authed, setup) {
        (Some(Authed(session)), None) => Ok(session.id),
        (Some(_), Some(_)) => Err(invalid("this server is already set up")),
        (None, Some(setup)) if !configured(&app.store).await? => {
            check_setup_code(app, &setup.setup_code)?;
            app.auth.check_setup(setup.setup_ticket.as_deref())?;
            Ok(setup_access(setup.setup_ticket.as_deref()))
        }
        (None, _) => Err(ApiError::new(StatusCode::UNAUTHORIZED, "sign in required")),
    }
}

pub(super) async fn start(
    Extension(app): Extension<AppState>,
    authed: Option<Authed>,
    Path(vendor): Path<String>,
    input: Option<Json<AccountStart>>,
) -> ApiResult<AccountStarted> {
    let setup = input.and_then(|Json(v)| v.setup);
    let access = access(&app, authed, setup.as_ref()).await?;
    if preset(&vendor).is_none_or(|p| p.kind != LlmKind::Account) {
        return Err(invalid("unknown account provider"));
    }
    let url = app.vault.accounts().provider_start(&vendor, access).map_err(|_| sign_in_failed())?;
    Ok(Json(AccountStarted { url }))
}

pub(super) async fn check(
    Extension(app): Extension<AppState>,
    authed: Option<Authed>,
    Json(input): Json<CheckConnection>,
) -> ApiResult<CheckedConnection> {
    let access = access(&app, authed, input.setup.as_ref()).await?;
    detached(async move { check_connection(&app, access, input).await.map(Json) }).await
}

/// What a discovery result means for a draft. With `keep`, the draft is worth
/// more than the list: a sign-in code is spent and must not be asked for again.
fn listed(
    result: Result<Vec<Discovered>, ListError>,
    keep: bool,
) -> Result<(Vec<Discovered>, ModelListing), ListError> {
    match result {
        Ok(models) => Ok((models, ModelListing::Ok)),
        Err(ListError::Unsupported) => Ok((vec![], ModelListing::Unsupported)),
        Err(ListError::Unreachable | ListError::Refused(_)) if keep => {
            Ok((vec![], ModelListing::Unreachable))
        }
        Err(error) => Err(error),
    }
}

/// Lists an existing draft again. Neither consumes it nor extends its life.
async fn retry(app: &UserScope, access: Uuid, id: Uuid) -> Result<CheckedConnection, ApiError> {
    let provider = app.drafts.get(id, app.owner, access)?;
    let (models, listing) = match listed(discover(app, &provider).await, true) {
        Ok(listed) => listed,
        Err(error) => {
            release(&app.store, &app.vault, app.drafts.drain(|d| d.id == id)).await;
            return Err(list_error(error, provider.config.account().is_some()));
        }
    };
    let names = models.iter().map(|m| m.id.clone()).collect();
    // It may have expired or been saved meanwhile.
    let mut all = app.drafts.0.lock().unwrap();
    let draft = all.get_mut(&id).filter(|d| d.usable(app.owner, access)).ok_or_else(expired)?;
    if listing == ModelListing::Ok {
        draft.models = models;
    }
    Ok(CheckedConnection { draft_id: id, models: names, listing })
}

async fn check_connection(
    app: &UserScope,
    access: Uuid,
    input: CheckConnection,
) -> Result<CheckedConnection, ApiError> {
    if let LlmConnection::Draft { draft_id } = input.connection {
        if input.replace.is_some() || input.keep_credentials {
            return Err(invalid("this check already has a target"));
        }
        return retry(app, access, draft_id).await;
    }
    let setup = input.setup.is_some();
    let previous = match input.replace {
        Some(_) if setup => return Err(invalid("nothing to replace during setup")),
        Some(id) => Some(app.store.llm().await?.find(id).cloned().ok_or_else(missing)?),
        None => None,
    };
    let keep = input.keep_credentials;
    if keep && previous.is_none() {
        return Err(invalid("only existing providers have credentials"));
    }
    let vendor = match &input.connection {
        LlmConnection::Account { vendor, .. } => Some(vendor.as_str()),
        _ => None,
    };
    if previous.as_ref().is_some_and(|p| p.config.account() != vendor) {
        return Err(invalid("an account can only be replaced by signing in to it again"));
    }
    let (provider, fresh) = match input.connection {
        LlmConnection::Account { vendor, callback } => {
            if keep || preset(&vendor).is_none_or(|p| p.kind != LlmKind::Account) {
                return Err(invalid("invalid account connection"));
            }
            let id = app
                .vault
                .accounts()
                .provider_finish(&vendor, access, &callback)
                .await
                .map_err(|_| sign_in_failed())?;
            let config = Config::Account { vendor };
            (build(config, Some(id), false, vec![], previous.as_ref()), Some(id))
        }
        connection => {
            let mut prepared = prepare(app, connection, setup, keep)?;
            if let Some(old) = &previous {
                let endpoint = old.endpoint();
                if let Config::Custom(new) = &mut prepared.config {
                    new.bifrost |= endpoint.bifrost && endpoint.base_url == new.base_url;
                }
            }
            let old = previous.as_ref().filter(|_| keep);
            let (credential, fresh) = prepared.seal(app, old).await?;
            let Prepared { config, bearer, header_names, .. } = prepared;
            (build(config, credential, bearer, header_names, previous.as_ref()), fresh)
        }
    };
    let account = provider.config.account().is_some();
    let (models, listing) = match listed(discover(app, &provider).await, account) {
        Ok(listed) => listed,
        Err(error) => {
            if let Some(id) = fresh {
                settle(&app.store, &app.vault, id).await;
            }
            return Err(list_error(error, account));
        }
    };
    let id = Uuid::new_v4();
    let names = models.iter().map(|m| m.id.clone()).collect();
    let displaced = app.drafts.insert(Draft {
        id,
        owner: app.owner,
        access,
        previous,
        provider,
        fresh,
        models,
        created: Instant::now(),
    });
    release(&app.store, &app.vault, displaced).await;
    Ok(CheckedConnection { draft_id: id, models: names, listing })
}

fn build(
    config: Config,
    credential: Option<Uuid>,
    bearer: bool,
    header_names: Vec<String>,
    previous: Option<&Provider>,
) -> Provider {
    let mut provider = Provider {
        id: previous.map_or_else(Uuid::new_v4, |p| p.id),
        name: previous.map(|p| p.name.clone()).unwrap_or_default(),
        config,
        credential,
        bearer,
        header_names,
        model_overrides: Default::default(),
        model_input_overrides: Default::default(),
        model_output_overrides: Default::default(),
        model_efforts: Default::default(),
        codex_version: previous.and_then(|p| p.codex_version.clone()),
        binding_key: None,
    };
    // The address and credential are part of the binding too, so this only
    // keeps history of the same endpoint, account and protocol.
    if let Some(old) = previous.filter(|p| p.endpoint().protocol == provider.endpoint().protocol) {
        provider.bind(old.binding_key());
    }
    provider
}

/// Adds the checked connection to `c`, optionally as the default.
pub(super) fn add(
    c: &mut Connections,
    draft: &Draft,
    name: Option<&str>,
    default_model: Option<&str>,
) -> Result<Provider, ApiError> {
    if draft.previous.is_some() {
        return Err(invalid("this check replaces an existing connection"));
    }
    let mut provider = draft.provider.clone();
    provider.name = match name {
        Some(name) => valid_name(name)?,
        None => automatic_name(c, &provider.config),
    };
    if let Some(model) = default_model {
        c.default_model = Some(DefaultModel { provider: provider.id, model: model_id(model)? });
    }
    c.providers.push(provider.clone());
    Ok(provider)
}

/// Applies the checked endpoint and credential to the connection it replaces.
pub(super) fn apply(current: &mut Provider, draft: &Draft) -> Result<(), ApiError> {
    let old = draft
        .previous
        .as_ref()
        .filter(|p| p.id == current.id)
        .ok_or_else(|| invalid("this check is for another connection"))?;
    // Another device changed the connection after the check.
    if (&old.config, old.credential) != (&current.config, current.credential) {
        return Err(expired());
    }
    let new = draft.provider.clone();
    *current = Provider {
        name: std::mem::take(&mut current.name),
        codex_version: current.codex_version.take(),
        model_overrides: std::mem::take(&mut current.model_overrides),
        model_input_overrides: std::mem::take(&mut current.model_input_overrides),
        model_output_overrides: std::mem::take(&mut current.model_output_overrides),
        model_efforts: std::mem::take(&mut current.model_efforts),
        ..new
    };
    Ok(())
}

pub(super) fn model_id(raw: &str) -> Result<String, ApiError> {
    let id = raw.trim();
    valid_model(id).then(|| id.to_owned()).ok_or_else(|| invalid("Choose a valid model ID."))
}

pub(super) fn valid_name(raw: &str) -> Result<String, ApiError> {
    let name = raw.trim();
    (!name.is_empty() && name.len() <= 512 && !name.chars().any(char::is_control))
        .then(|| name.to_owned())
        .ok_or_else(|| invalid("Enter a connection name."))
}

fn automatic_name(c: &Connections, config: &Config) -> String {
    let base = match config {
        Config::Custom(endpoint) => reqwest::Url::parse(&endpoint.base_url)
            .ok()
            .and_then(|u| u.host_str().map(str::to_owned))
            .unwrap_or_else(|| "Custom".into()),
        _ => config.preset_id().and_then(preset).map_or_else(|| "Custom".into(), |p| p.name),
    };
    let taken = |name: &str| c.providers.iter().any(|p| p.name.to_lowercase() == name.to_lowercase());
    if !taken(&base) {
        return base;
    }
    (2..).map(|n| format!("{base} {n}")).find(|name| !taken(name)).expect("unbounded")
}

struct Prepared {
    config: Config,
    fields: BTreeMap<String, String>,
    bearer: bool,
    header_names: Vec<String>,
}

impl Prepared {
    async fn seal(
        &mut self,
        app: &UserScope,
        old: Option<&Provider>,
    ) -> Result<(Option<Uuid>, Option<Uuid>), ApiError> {
        let endpoint = self.config.endpoint();
        let mut retained = BTreeSet::new();
        if let Some(old) = old {
            if !endpoint.accepts_credentials_of(&old.endpoint())
                || (!self.fields.is_empty() && !matches!(self.config, Config::Custom(_)))
            {
                return Err(invalid("replace credentials when changing authentication or endpoint"));
            }
            if crate::llm::legacy_slot(old) {
                return Err(invalid("replace credentials containing legacy reserved header names"));
            }
            retained.extend(old.header_names.iter().cloned());
            if old.bearer {
                retained.insert("token".into());
            }
        }
        let original = retained.clone();
        let mut required = BTreeSet::new();
        for template in endpoint.header_templates.values() {
            required
                .extend(crate::llm::header_fields(template).map_err(|_| invalid("invalid header template"))?);
        }
        let needs_reference =
            |name: &str| crate::llm::slot(name) || (name == "token" && endpoint.auth == "none");
        retained.retain(|key| !needs_reference(key) || required.contains(key));
        for (key, value) in &self.fields {
            let replaced = retained.remove(key);
            if value.is_empty() && (!replaced || crate::llm::slot(key)) {
                return Err(invalid("invalid header removal"));
            }
            if needs_reference(key) && !required.contains(key) {
                return Err(invalid("unused provider secret"));
            }
        }
        self.fields.retain(|_, v| !v.is_empty());
        let mut names = retained.clone();
        names.extend(self.fields.keys().cloned());
        if !required.is_subset(&names) || names.iter().any(|k| endpoint.header_templates.contains_key(k)) {
            return Err(invalid("missing or conflicting provider credential"));
        }
        self.bearer = names.remove("token");
        self.header_names = names.into_iter().collect();
        let prior = old.and_then(|p| p.credential);
        if self.fields.is_empty() && retained == original {
            return Ok((prior, None));
        }
        if self.fields.is_empty() && retained.is_empty() {
            return Ok((None, None));
        }
        let changes = PutSecret {
            kind: SecretKind::ApiToken,
            name: "LLM connection".into(),
            origins: vec![endpoint.base_url.clone()],
            fields: std::mem::take(&mut self.fields),
        };
        let vault = app.vault.proxy_client();
        let id = if retained.is_empty() {
            vault.create_connection_draft(&changes, &endpoint.base_url).await?
        } else {
            vault
                .derive_connection_draft(
                    prior.ok_or_else(|| invalid("missing provider credential"))?,
                    changes,
                    &endpoint.base_url,
                    &retained.into_iter().collect::<Vec<_>>(),
                )
                .await?
        };
        Ok((Some(id), Some(id)))
    }
}

fn address(raw: &str) -> Result<String, ApiError> {
    let url = reqwest::Url::parse(raw.trim()).map_err(|_| invalid("invalid base URL"))?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host().is_none()
        || url.password().is_some()
        || !url.username().is_empty()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(invalid("use an HTTP(S) URL without credentials, query or fragment"));
    }
    Ok(url.as_str().trim_end_matches('/').to_owned())
}

fn prepare(
    app: &UserScope,
    connection: LlmConnection,
    setup: bool,
    keep: bool,
) -> Result<Prepared, ApiError> {
    match connection {
        LlmConnection::Preset { preset: id, base_url, api_key } => {
            let preset = preset(&id).ok_or_else(|| invalid("unknown preset"))?;
            let base_url = match (preset.kind, base_url) {
                (LlmKind::ApiKey, None) => None,
                (LlmKind::ApiKey, Some(_)) => return Err(invalid("this preset has a fixed endpoint")),
                (LlmKind::Local, Some(url)) => Some(address(&url)?),
                (LlmKind::Local, None) => return Err(invalid("enter the server address")),
                (LlmKind::Account | LlmKind::Custom, _) => return Err(invalid("unknown preset")),
            };
            if preset.kind == LlmKind::ApiKey
                && !keep
                && api_key.as_deref().is_none_or(|k| k.trim().is_empty())
            {
                return Err(invalid("enter an API key"));
            }
            sealed(Config::Preset { preset: id, base_url }, api_key, BTreeMap::new())
        }
        LlmConnection::Custom {
            base_url,
            protocol,
            auth,
            auth_header,
            header_templates,
            extra_body,
            api_key,
            headers,
        } => {
            let endpoint = custom(&base_url, protocol, auth, &auth_header, header_templates, extra_body)?;
            sealed(Config::Custom(endpoint), api_key, headers)
        }
        // The server's own key only ever goes to the server's own endpoint.
        LlmConnection::Server {} if setup => {
            let mut endpoint = custom(
                &app.args.llm_base_url,
                "chat".into(),
                "bearer".into(),
                "",
                BTreeMap::new(),
                Default::default(),
            )?;
            endpoint.bifrost = true;
            sealed(Config::Custom(endpoint), app.args.llm_api_key.clone(), BTreeMap::new())
        }
        LlmConnection::Server {} => Err(invalid("the server default is only available during setup")),
        LlmConnection::Account { .. } | LlmConnection::Draft { .. } => Err(invalid("invalid connection")),
    }
}

fn custom(
    base_url: &str,
    protocol: String,
    auth: String,
    auth_header: &str,
    templates: BTreeMap<String, String>,
    extra_body: serde_json::Map<String, serde_json::Value>,
) -> Result<Endpoint, ApiError> {
    if !matches!(protocol.as_str(), "chat" | "responses" | "messages" | "gemini") {
        return Err(invalid("unknown protocol"));
    }
    let auth_header = match auth.as_str() {
        "header" => {
            let key = header_name(auth_header)?;
            if crate::llm::slot(&key) || key == "authorization" {
                return Err(invalid("reserved key header"));
            }
            key
        }
        "bearer" | "none" if auth_header.is_empty() => String::new(),
        _ => return Err(invalid("invalid authentication or key header")),
    };
    if extra_body.keys().any(|key| key.trim().is_empty() || protected_field(key)) {
        return Err(invalid("invalid or protected request field"));
    }
    let mut header_templates = BTreeMap::new();
    for (key, value) in templates {
        let key = header_name(&key)?;
        let refs = crate::llm::header_fields(&value).map_err(|_| invalid("invalid header template"))?;
        if key == auth_header
            || crate::llm::slot(&key)
            || (key == "authorization" && auth != "none")
            || (matches!(key.as_str(), "authorization" | "x-api-key" | "x-goog-api-key" | "cookie")
                && refs.is_empty())
            || header_templates.insert(key, value).is_some()
        {
            return Err(invalid("reserved, duplicate or invalid public header"));
        }
    }
    Ok(Endpoint {
        base_url: address(base_url)?,
        protocol,
        auth,
        auth_header,
        header_templates,
        extra_body,
        bifrost: false,
    })
}

fn sealed(
    config: Config,
    api_key: Option<String>,
    headers: BTreeMap<String, String>,
) -> Result<Prepared, ApiError> {
    let endpoint = config.endpoint();
    let mut fields = BTreeMap::new();
    for (key, value) in headers {
        let key = header_name(&key)?;
        if key == endpoint.auth_header
            || (key == "authorization" && endpoint.auth != "none")
            || (!value.is_empty() && value.trim().is_empty())
            || value.len() > 8192
            || HeaderValue::from_str(&value).is_err()
            || fields.insert(key, value).is_some()
        {
            return Err(invalid("reserved, duplicate or invalid header"));
        }
    }
    if let Some(token) = api_key.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        if token.len() > 8192 {
            return Err(invalid("invalid API key"));
        }
        HeaderValue::from_str(token).map_err(|_| invalid("invalid API key"))?;
        fields.insert("token".into(), token.into());
    }
    Ok(Prepared { config, fields, bearer: false, header_names: vec![] })
}

fn header_name(raw: &str) -> Result<String, ApiError> {
    let key = HeaderName::try_from(raw).map_err(|_| invalid("invalid header name"))?.to_string();
    if matches!(
        key.as_str(),
        "token"
            | "host"
            | "content-type"
            | "content-length"
            | "connection"
            | "transfer-encoding"
            | "upgrade"
            | "te"
            | "trailer"
            | "expect"
            | "accept-encoding"
            | "keep-alive"
            | "x-bf-mcp-include-tools"
            | "x-bf-mcp-include-clients"
    ) || key.starts_with("proxy-")
    {
        return Err(invalid("reserved header"));
    }
    Ok(key)
}

// Also reserve optional request fields when this particular call omits them
// (e.g. non-streaming retries and calls with no tools or output limit).
fn protected_field(key: &str) -> bool {
    matches!(
        key.replace('_', "").to_ascii_lowercase().as_str(),
        "model"
            | "messages"
            | "input"
            | "instructions"
            | "system"
            | "systeminstruction"
            | "contents"
            | "stream"
            | "streamoptions"
            | "tools"
            | "toolchoice"
            | "toolconfig"
            | "functions"
            | "functioncall"
            | "paralleltoolcalls"
            | "maxtokens"
            | "maxcompletiontokens"
            | "maxoutputtokens"
            | "generationconfig"
            | "reasoning"
            | "reasoningeffort"
            | "outputconfig"
            | "store"
            | "include"
            | "previousresponseid"
            | "conversation"
            | "prompt"
            | "cachedcontent"
            | "mcpservers"
            | "background"
    )
}

#[cfg(test)]
mod tests;
