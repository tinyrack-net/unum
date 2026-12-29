//! Saved connections. Endpoints and credentials only change through a checked
//! draft (see [`connections`]).
use super::{
    connections::{self, detached, invalid, missing, model_id, valid_name},
    *,
};
use crate::{
    llm::{ListError, catalog::Catalog},
    store::{Connections, Provider, presets, valid_model},
};
use std::collections::{BTreeMap, BTreeSet};
use unum_proto::client::{
    AutomaticWindow, DefaultModel, LlmProviderView, LlmProviders, PatchLlmProvider, SaveConnection,
};

fn view(c: &Connections, catalog: &Catalog) -> LlmProviders {
    let providers = c
        .providers
        .iter()
        .map(|p| {
            let endpoint = p.endpoint();
            let default = c.default_model.as_ref().filter(|d| d.provider == p.id).map(|d| &d.model);
            let models: BTreeSet<_> = default
                .into_iter()
                .chain(p.model_overrides.keys())
                .chain(p.model_input_overrides.keys())
                .chain(p.model_output_overrides.keys())
                .chain(p.model_efforts.keys())
                .collect();
            let mut automatic_windows = BTreeMap::new();
            let mut automatic_inputs = BTreeMap::new();
            let mut automatic_outputs = BTreeMap::new();
            for id in models {
                let key = p.window_key(id);
                let (window, window_source) = catalog.resolve(&key, id, None);
                automatic_windows.insert(id.clone(), AutomaticWindow { window, window_source });
                let info = catalog.get(&key);
                if let Some(input) = info.input {
                    automatic_inputs.insert(id.clone(), input);
                }
                if let Some(output) = info.output {
                    automatic_outputs.insert(id.clone(), output);
                }
            }
            LlmProviderView {
                id: p.id,
                name: p.name.clone(),
                codex_version: p.codex_version.clone(),
                codex_default_version: p.codex_default_version().map(str::to_owned),
                kind: p.config.kind(),
                preset: p.config.preset_id().map(str::to_owned),
                model_overrides: p.model_overrides.clone(),
                model_input_overrides: p.model_input_overrides.clone(),
                model_output_overrides: p.model_output_overrides.clone(),
                model_efforts: p.model_efforts.clone(),
                automatic_windows,
                automatic_inputs,
                automatic_outputs,
                key_source: if p.bearer || p.config.account().is_some() { "vault" } else { "none" }.into(),
                base_url: endpoint.base_url,
                protocol: endpoint.protocol,
                auth: endpoint.auth,
                auth_header: endpoint.auth_header,
                header_templates: endpoint.header_templates,
                extra_body: endpoint.extra_body,
                header_names: p.header_names.clone(),
            }
        })
        .collect();
    LlmProviders { presets: presets(), providers, default_model: c.default_model.clone() }
}

pub(super) async fn list(Extension(app): Extension<AppState>, _: Authed) -> ApiResult<LlmProviders> {
    Ok(Json(view(&app.store.llm().await?, &app.models)))
}

pub(super) async fn create(
    Extension(app): Extension<AppState>,
    Authed(session): Authed,
    Json(input): Json<SaveConnection>,
) -> ApiResult<LlmProviders> {
    detached(async move {
        let _guard = app.store.llm_lock.lock().await;
        let mut c = app.store.llm().await?;
        let draft = app.drafts.take(input.draft_id, app.owner, session.id)?;
        let saved = async {
            let p = connections::add(&mut c, &draft, input.name.as_deref(), input.default_model.as_deref())?;
            app.store.set_llm(&c).await?;
            Ok::<_, ApiError>(p)
        }
        .await;
        match saved {
            Ok(p) => connections::commit(&app, draft, &p).await,
            Err(e) => {
                app.drafts.restore(Some(draft));
                return Err(e);
            }
        }
        Ok(Json(view(&c, &app.models)))
    })
    .await
}

fn edit(p: &mut Provider, input: PatchLlmProvider) -> Result<(), ApiError> {
    if let Some(version) = input.codex_version {
        if p.codex_default_version().is_none() {
            return Err(invalid("Only Codex accounts support a client version."));
        }
        if !version.is_empty() && !p.accepts_codex_version(&version) {
            return Err(invalid("Invalid Codex client version."));
        }
        p.codex_version = (!version.is_empty()).then_some(version);
    }
    if let Some(name) = input.name {
        p.name = valid_name(&name)?;
    }
    if let Some(overrides) = input.model_overrides {
        for (id, settings) in &overrides {
            if !valid_model(id) {
                return Err(invalid("Choose a valid model ID."));
            }
            if !(1024..=100_000_000).contains(&settings.context_window) {
                return Err(invalid("Invalid context window"));
            }
        }
        p.model_overrides = overrides;
    }
    for (values, target, min) in [
        (input.model_input_overrides, &mut p.model_input_overrides, 1024),
        (input.model_output_overrides, &mut p.model_output_overrides, 1),
    ] {
        if let Some(values) = values {
            for (id, limit) in &values {
                if !valid_model(id) {
                    return Err(invalid("Choose a valid model ID."));
                }
                if !(min..=100_000_000).contains(limit) {
                    return Err(invalid("Invalid model token limit"));
                }
            }
            *target = values;
        }
    }
    if let Some(efforts) = input.model_efforts {
        for (id, level) in &efforts {
            if !valid_model(id) {
                return Err(invalid("Choose a valid model ID."));
            }
            if !crate::llm::effort::valid(level) {
                return Err(invalid("Invalid thinking level"));
            }
        }
        p.model_efforts = efforts;
    }
    Ok(())
}

pub(super) async fn update(
    Extension(app): Extension<AppState>,
    Authed(session): Authed,
    Path(id): Path<Uuid>,
    Json(input): Json<PatchLlmProvider>,
) -> ApiResult<LlmProviders> {
    detached(async move {
        let _guard = app.store.llm_lock.lock().await;
        let mut c = app.store.llm().await?;
        let index = c.providers.iter().position(|p| p.id == id).ok_or_else(missing)?;
        let old = c.providers[index].credential;
        let draft = input.draft_id.map(|d| app.drafts.take(d, app.owner, session.id)).transpose()?;
        let saved = async {
            let p = &mut c.providers[index];
            if let Some(draft) = &draft {
                connections::apply(p, draft)?;
            }
            edit(p, input)?;
            app.store.set_llm(&c).await?;
            Ok::<_, ApiError>(())
        }
        .await;
        if let Err(e) = saved {
            app.drafts.restore(draft);
            return Err(e);
        }
        if let Some(draft) = draft {
            connections::commit(&app, draft, &c.providers[index]).await;
        }
        discard(&app, &c, old).await;
        Ok(Json(view(&c, &app.models)))
    })
    .await
}

/// Deletes a replaced credential unless a saved connection still uses it.
async fn discard(app: &UserScope, c: &Connections, id: Option<Uuid>) {
    if let Some(id) = id
        && !c.uses(id)
        && app.vault.delete(id).await.is_err()
    {
        warn!(%id, "could not remove old LLM credential");
    }
}

pub(super) async fn remove(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<LlmProviders> {
    detached(async move {
        let _guard = app.store.llm_lock.lock().await;
        let mut c = app.store.llm().await?;
        let index = c.providers.iter().position(|p| p.id == id).ok_or_else(missing)?;
        if c.default_model.as_ref().is_some_and(|d| d.provider == id) {
            if c.providers.len() > 1 {
                return Err(ApiError::new(
                    StatusCode::CONFLICT,
                    "choose a default model from another provider first",
                )
                .code(unum_proto::client::ConnectionErrorCode::Invalid));
            }
            c.default_model = None;
        }
        let old = c.providers.remove(index);
        app.store.set_llm(&c).await?;
        discard(&app, &c, old.credential).await;
        Ok(Json(view(&c, &app.models)))
    })
    .await
}

pub(super) async fn select(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(input): Json<DefaultModel>,
) -> ApiResult<LlmProviders> {
    let model = model_id(&input.model)?;
    let _guard = app.store.llm_lock.lock().await;
    let mut c = app.store.llm().await?;
    c.find(input.provider).ok_or_else(missing)?;
    c.default_model = Some(DefaultModel { model, ..input });
    app.store.set_llm(&c).await?;
    Ok(Json(view(&c, &app.models)))
}

/// Empty when the endpoint has no model list.
pub(super) async fn models(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<Vec<String>> {
    let c = app.store.llm().await?;
    let p = c.find(id).ok_or_else(missing)?;
    match connections::discover(&app, p).await {
        Ok(models) => {
            connections::record(&app, p, &models).await;
            Ok(Json(models.into_iter().map(|m| m.id).collect()))
        }
        Err(ListError::Unsupported) => Ok(Json(vec![])),
        Err(error) => Err(connections::list_error(error, p.config.account().is_some())),
    }
}

#[derive(serde::Deserialize)]
pub(super) struct OptionsQuery {
    model: String,
}

pub(super) async fn options(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    axum::extract::Query(query): axum::extract::Query<OptionsQuery>,
) -> ApiResult<unum_proto::client::ModelOptions> {
    let c = app.store.llm().await?;
    let p = c.find(id).ok_or_else(missing)?;
    let key = p.window_key(&query.model);
    let info = app.models.get(&key);
    let (window, window_source) = app.models.resolve(&key, &query.model, None);
    Ok(Json(unum_proto::client::ModelOptions {
        automatic_window: Some(AutomaticWindow { window, window_source }),
        automatic_input: info.input,
        automatic_output: info.output,
        efforts: app.models.efforts(&key, &query.model),
        default_effort: p.model_efforts.get(&query.model).cloned(),
    }))
}
