//! agent-core: client gateway and agent loop.
//!
//! core never executes model-generated code. Everything that touches an
//! execution environment goes through env-hub, so a broken environment can
//! never take the agent down.

mod agent;
mod hub;
mod llm;
mod tools;

use std::{net::SocketAddr, sync::Arc};

use agent_proto::{
    client::{ClientToCore, CoreToClient},
    hub::{CreateEnvRequest, RepairRequest},
};
use anyhow::Result;
use axum::{
    Json, Router,
    extract::{
        Path, Query, State,
        ws::{Message, WebSocket, WebSocketUpgrade},
    },
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::{get, post},
};
use clap::Parser;
use futures::{SinkExt, StreamExt};
use serde::Deserialize;
use tokio::sync::mpsc;
use tracing::{info, warn};

use crate::{agent::Agent, hub::HubClient, llm::LlmClient};

#[derive(Debug, Parser)]
#[command(version, about = "AGENT core")]
struct Args {
    #[arg(long, env = "CORE_LISTEN", default_value = "0.0.0.0:7000")]
    listen: SocketAddr,
    /// Token clients present (Authorization header or `token` query parameter).
    #[arg(long, env = "CORE_TOKEN", hide_env_values = true)]
    token: String,
    #[arg(long, env = "HUB_URL", default_value = "http://env-hub:7100")]
    hub_url: String,
    #[arg(long, env = "HUB_API_TOKEN", hide_env_values = true)]
    hub_token: String,
    /// OpenAI-compatible API base URL.
    #[arg(
        long,
        env = "LLM_BASE_URL",
        default_value = "https://api.openai.com/v1"
    )]
    llm_base_url: String,
    #[arg(long, env = "LLM_API_KEY", hide_env_values = true)]
    llm_api_key: Option<String>,
    #[arg(long, env = "LLM_MODEL", default_value = "gpt-4.1")]
    llm_model: String,
}

struct App {
    token: String,
    hub: HubClient,
    llm: LlmClient,
}

type AppState = Arc<App>;

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "agent_core=info".into()),
        )
        .init();
    let args = Args::parse();
    let app = Arc::new(App {
        token: args.token.clone(),
        hub: HubClient::new(args.hub_url.clone(), args.hub_token.clone()),
        llm: LlmClient::new(
            args.llm_base_url.clone(),
            args.llm_api_key.clone(),
            args.llm_model.clone(),
        ),
    });

    let router = Router::new()
        .route("/healthz", get(|| async { "ok" }))
        .route("/ws", get(ws_handler))
        .route("/api/runtimes", get(list_runtimes))
        .route("/api/envs", get(list_envs).post(create_env))
        .route("/api/envs/{name}", axum::routing::delete(delete_env))
        .route("/api/envs/{name}/repair", post(repair_env))
        .with_state(app);

    let listener = tokio::net::TcpListener::bind(args.listen).await?;
    info!(addr = %args.listen, model = %args.llm_model, "agent-core listening");
    axum::serve(listener, router).await?;
    Ok(())
}

// ---------------------------------------------------------------------------
// Auth

#[derive(Deserialize)]
struct TokenQuery {
    token: Option<String>,
}

fn authorize(app: &App, headers: &HeaderMap, query: Option<&str>) -> Result<(), ApiError> {
    let header = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "));
    match header.or(query) {
        Some(t) if t == app.token => Ok(()),
        _ => Err(ApiError(StatusCode::UNAUTHORIZED, "unauthorized".into())),
    }
}

struct ApiError(StatusCode, String);

impl From<anyhow::Error> for ApiError {
    fn from(e: anyhow::Error) -> Self {
        Self(StatusCode::BAD_GATEWAY, format!("{e:#}"))
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (self.0, Json(serde_json::json!({"error": self.1}))).into_response()
    }
}

// ---------------------------------------------------------------------------
// REST: environment management for the client UI

async fn list_runtimes(
    State(app): State<AppState>,
    headers: HeaderMap,
) -> Result<Response, ApiError> {
    authorize(&app, &headers, None)?;
    Ok(Json(app.hub.runtimes().await?).into_response())
}

async fn list_envs(State(app): State<AppState>, headers: HeaderMap) -> Result<Response, ApiError> {
    authorize(&app, &headers, None)?;
    Ok(Json(app.hub.list().await?).into_response())
}

async fn create_env(
    State(app): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<CreateEnvRequest>,
) -> Result<Response, ApiError> {
    authorize(&app, &headers, None)?;
    Ok(Json(app.hub.create(&req).await?).into_response())
}

async fn delete_env(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(name): Path<String>,
) -> Result<StatusCode, ApiError> {
    authorize(&app, &headers, None)?;
    app.hub.delete(&name).await?;
    Ok(StatusCode::NO_CONTENT)
}

async fn repair_env(
    State(app): State<AppState>,
    headers: HeaderMap,
    Path(name): Path<String>,
    Json(req): Json<RepairRequest>,
) -> Result<Response, ApiError> {
    authorize(&app, &headers, None)?;
    Ok(Json(app.hub.repair(&name, &req).await?).into_response())
}

// ---------------------------------------------------------------------------
// WebSocket: chat

async fn ws_handler(
    State(app): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<TokenQuery>,
    ws: WebSocketUpgrade,
) -> Result<Response, ApiError> {
    authorize(&app, &headers, q.token.as_deref())?;
    Ok(ws.on_upgrade(move |socket| chat_session(app, socket)))
}

async fn chat_session(app: AppState, socket: WebSocket) {
    let (mut sink, mut stream) = socket.split();
    let (out_tx, mut out_rx) = mpsc::channel::<CoreToClient>(64);
    let writer = tokio::spawn(async move {
        while let Some(msg) = out_rx.recv().await {
            let Ok(text) = serde_json::to_string(&msg) else {
                continue;
            };
            if sink.send(Message::Text(text.into())).await.is_err() {
                break;
            }
        }
    });

    let mut agent = Agent::new(app.llm.clone(), app.hub.clone());
    while let Some(Ok(msg)) = stream.next().await {
        let Message::Text(text) = msg else { continue };
        match serde_json::from_str::<ClientToCore>(&text) {
            Ok(ClientToCore::UserMessage { text }) => {
                if let Err(e) = agent.turn(text, &out_tx).await {
                    warn!("turn failed: {e:#}");
                    let _ = out_tx
                        .send(CoreToClient::Error {
                            message: format!("{e:#}"),
                        })
                        .await;
                }
                let _ = out_tx.send(CoreToClient::TurnDone).await;
            }
            Ok(ClientToCore::Reset) => agent.reset(),
            Err(e) => {
                let _ = out_tx
                    .send(CoreToClient::Error {
                        message: format!("bad message: {e}"),
                    })
                    .await;
            }
        }
    }
    drop(out_tx);
    let _ = writer.await;
}
