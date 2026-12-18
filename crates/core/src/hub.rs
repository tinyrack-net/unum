//! env-hub control API client.

use agent_proto::{
    envd::{Op, OpResult},
    hub::{CreateEnvRequest, CreateEnvResponse, EnvInfo, ErrorBody, RepairRequest, SnapshotRequest},
};
use anyhow::{Result, bail};
use serde::{Serialize, de::DeserializeOwned};

#[derive(Clone)]
pub struct HubClient {
    http: reqwest::Client,
    base: String,
    token: String,
}

#[derive(Debug, serde::Deserialize, Serialize)]
pub struct RepairResponse {
    pub summary: String,
    pub env: EnvInfo,
}

impl HubClient {
    pub fn new(base: String, token: String) -> Self {
        Self { http: reqwest::Client::new(), base: base.trim_end_matches('/').to_string(), token }
    }

    pub async fn live(
        &self,
        req: &agent_proto::runtime::Execution,
    ) -> Result<tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>>
    {
        use futures::SinkExt;
        use tokio_tungstenite::tungstenite::{Message, client::IntoClientRequest};
        let mut request = self.url("/runtime/live").replacen("http", "ws", 1).into_client_request()?;
        request.headers_mut().insert("authorization", format!("Bearer {}", self.token).parse()?);
        let (mut ws, _) = tokio_tungstenite::connect_async(request).await?;
        ws.send(Message::Text(serde_json::to_string(req)?.into())).await?;
        Ok(ws)
    }
    pub async fn execute(
        &self,
        req: &agent_proto::runtime::Execution,
    ) -> Result<agent_proto::runtime::Output> {
        self.send(self.http.post(self.url("/runtime/execute")).json(req)).await
    }

    pub async fn list(&self) -> Result<Vec<EnvInfo>> {
        self.send(self.http.get(self.url("/envs"))).await
    }

    pub async fn get(&self, name: &str) -> Result<EnvInfo> {
        self.send(self.http.get(self.url(&format!("/envs/{name}")))).await
    }

    pub async fn create(&self, req: &CreateEnvRequest) -> Result<CreateEnvResponse> {
        self.send(self.http.post(self.url("/envs")).json(req)).await
    }

    pub async fn delete(&self, name: &str) -> Result<()> {
        let resp =
            self.http.delete(self.url(&format!("/envs/{name}"))).bearer_auth(&self.token).send().await?;
        if !resp.status().is_success() {
            bail!("{}", error_text(resp).await);
        }
        Ok(())
    }

    pub async fn op(&self, name: &str, op: &Op) -> Result<OpResult> {
        self.send(self.http.post(self.url(&format!("/envs/{name}/ops"))).json(op)).await
    }

    pub async fn snapshot(&self, name: &str, label: &str) -> Result<EnvInfo> {
        let req = SnapshotRequest { label: label.to_string() };
        self.send(self.http.post(self.url(&format!("/envs/{name}/snapshots"))).json(&req)).await
    }

    pub async fn repair(&self, name: &str, req: &RepairRequest) -> Result<RepairResponse> {
        self.send(self.http.post(self.url(&format!("/envs/{name}/repair"))).json(req)).await
    }

    pub async fn runtimes(&self) -> Result<Vec<String>> {
        self.send(self.http.get(self.url("/runtimes"))).await
    }

    fn url(&self, path: &str) -> String {
        format!("{}{path}", self.base)
    }

    async fn send<T: DeserializeOwned>(&self, req: reqwest::RequestBuilder) -> Result<T> {
        let resp = req.bearer_auth(&self.token).send().await?;
        if !resp.status().is_success() {
            bail!("{}", error_text(resp).await);
        }
        Ok(resp.json().await?)
    }
}

async fn error_text(resp: reqwest::Response) -> String {
    let status = resp.status();
    match resp.json::<ErrorBody>().await {
        Ok(b) => b.error,
        Err(_) => format!("env-hub returned {status}"),
    }
}
