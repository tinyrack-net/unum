//! Client for the vault service. core stores and lists secrets and asks the
//! vault to use them; it never receives a secret value back.

use std::time::Duration;

use agent_proto::vault::{
    OAuthFinish, OAuthStart, OAuthStarted, ProxyRequest, ProxyResponse, PutSecret, SecretInfo, VaultError,
};
use anyhow::{Context, Result, bail};
use uuid::Uuid;

#[derive(Clone)]
pub struct VaultClient {
    http: reqwest::Client,
    base: String,
    token: String,
}

impl VaultClient {
    pub fn new(base: String, token: String) -> Self {
        Self {
            http: reqwest::Client::builder().timeout(Duration::from_secs(150)).build().expect("http client"),
            base: base.trim_end_matches('/').to_string(),
            token,
        }
    }

    async fn send<T: serde::de::DeserializeOwned>(&self, req: reqwest::RequestBuilder) -> Result<T> {
        let resp = req.bearer_auth(&self.token).send().await.context("vault unreachable")?;
        let status = resp.status();
        if !status.is_success() {
            let msg = resp.json::<VaultError>().await.map(|e| e.error).unwrap_or_else(|_| status.to_string());
            bail!("{msg}");
        }
        resp.json().await.context("invalid vault response")
    }

    pub async fn list(&self) -> Result<Vec<SecretInfo>> {
        self.send(self.http.get(format!("{}/secrets", self.base))).await
    }

    pub async fn create(&self, secret: &PutSecret) -> Result<SecretInfo> {
        self.send(self.http.post(format!("{}/secrets", self.base)).json(secret)).await
    }

    pub async fn replace(&self, id: Uuid, secret: &PutSecret) -> Result<SecretInfo> {
        self.send(self.http.put(format!("{}/secrets/{id}", self.base)).json(secret)).await
    }

    pub async fn delete(&self, id: Uuid) -> Result<()> {
        let resp = self
            .http
            .delete(format!("{}/secrets/{id}", self.base))
            .bearer_auth(&self.token)
            .send()
            .await
            .context("vault unreachable")?;
        if !resp.status().is_success() {
            bail!("{}", resp.json::<VaultError>().await.map(|e| e.error).unwrap_or_default());
        }
        Ok(())
    }

    pub async fn oauth_start(&self, req: &OAuthStart) -> Result<OAuthStarted> {
        self.send(self.http.post(format!("{}/oauth/start", self.base)).json(req)).await
    }

    pub async fn oauth_finish(&self, req: &OAuthFinish) -> Result<SecretInfo> {
        self.send(self.http.post(format!("{}/oauth/finish", self.base)).json(req)).await
    }

    pub async fn proxy(&self, req: &ProxyRequest) -> Result<ProxyResponse> {
        self.send(self.http.post(format!("{}/proxy", self.base)).json(req)).await
    }
}
