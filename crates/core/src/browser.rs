//! Browser tools. One browser per conversation, opened on first use and
//! closed by browser-hub when idle (its sign-in state is kept in the vault, so
//! a new browser picks up where the old one left off).
//!
//! The agent sees pages as text with numbered elements. Sign-ins are filled
//! from the vault by browser-hub; the agent picks or asks for a credential
//! and never sees its values.

use std::{collections::HashMap, sync::Arc, time::Duration};

use agent_proto::{
    browser::{Action, LoginForm, LoginRequest, PageView, Screenshot, SessionInfo},
    client::{CredentialField, RequestKind},
    vault::SecretKind,
};
use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::sync::Mutex;
use uuid::Uuid;

use crate::{
    chat::{Answer, Conversation},
    llm::{FunctionSpec, ToolSpec},
    vault::VaultClient,
};

#[derive(Clone)]
pub struct Browsers {
    http: reqwest::Client,
    base: String,
    token: String,
    /// Conversation -> browser session.
    sessions: Arc<Mutex<HashMap<Uuid, Uuid>>>,
}

impl Browsers {
    pub fn new(base: String, token: String) -> Self {
        Self {
            http: reqwest::Client::builder().timeout(Duration::from_secs(120)).build().expect("http client"),
            base: base.trim_end_matches('/').to_string(),
            token,
            sessions: Arc::default(),
        }
    }

    pub fn configured(&self) -> bool {
        !self.token.is_empty()
    }

    async fn send<T: serde::de::DeserializeOwned>(
        &self,
        req: reqwest::RequestBuilder,
    ) -> Result<(u16, Option<T>)> {
        let resp = req.bearer_auth(&self.token).send().await.context("the browser service is unreachable")?;
        let status = resp.status().as_u16();
        if status == 404 {
            return Ok((404, None));
        }
        if !resp.status().is_success() {
            let v: Value = resp.json().await.unwrap_or(Value::Null);
            bail!("{}", v.get("error").and_then(Value::as_str).unwrap_or("browser error"));
        }
        Ok((status, Some(resp.json().await.context("invalid browser response")?)))
    }

    async fn session(&self, conv: Uuid) -> Result<Uuid> {
        let mut s = self.sessions.lock().await;
        if let Some(id) = s.get(&conv) {
            return Ok(*id);
        }
        let (_, info) = self.send::<SessionInfo>(self.http.post(format!("{}/sessions", self.base))).await?;
        let id = info.context("could not start a browser")?.id;
        s.insert(conv, id);
        Ok(id)
    }

    /// Calls a session endpoint; a session browser-hub closed (idle) is
    /// replaced by a new one once, which starts on about:blank.
    async fn call<T: serde::de::DeserializeOwned>(
        &self,
        conv: Uuid,
        req: impl Fn(Uuid) -> reqwest::RequestBuilder,
    ) -> Result<(T, bool)> {
        let id = self.session(conv).await?;
        match self.send::<T>(req(id)).await? {
            (_, Some(v)) => Ok((v, false)),
            _ => {
                self.sessions.lock().await.remove(&conv);
                let id = self.session(conv).await?;
                let (_, v) = self.send::<T>(req(id)).await?;
                Ok((v.context("the browser was closed")?, true))
            }
        }
    }

    pub async fn act(&self, conv: Uuid, action: &Action) -> Result<(PageView, bool)> {
        self.call(conv, |id| self.http.post(format!("{}/sessions/{id}/act", self.base)).json(action)).await
    }

    pub async fn screenshot(&self, conv: Uuid) -> Result<Screenshot> {
        Ok(self.call(conv, |id| self.http.post(format!("{}/sessions/{id}/screenshot", self.base))).await?.0)
    }

    async fn login_form(&self, conv: Uuid) -> Result<LoginForm> {
        Ok(self.call(conv, |id| self.http.get(format!("{}/sessions/{id}/login_form", self.base))).await?.0)
    }

    async fn login(&self, conv: Uuid, secret: Uuid) -> Result<PageView> {
        let body = LoginRequest { secret };
        Ok(self
            .call(conv, |id| self.http.post(format!("{}/sessions/{id}/login", self.base)).json(&body))
            .await?
            .0)
    }

    pub async fn close(&self, conv: Uuid) {
        let id = self.sessions.lock().await.remove(&conv);
        if let Some(id) = id {
            let _ = self
                .http
                .delete(format!("{}/sessions/{id}", self.base))
                .bearer_auth(&self.token)
                .send()
                .await;
        }
    }
}

fn spec(name: &'static str, description: &'static str, parameters: Value) -> ToolSpec {
    ToolSpec { kind: "function", function: FunctionSpec { name, description, parameters } }
}

pub fn specs() -> Vec<ToolSpec> {
    let r = json!({"type": "integer", "description": "Element number from the latest page view"});
    vec![
        spec(
            "browser_open",
            "Open a web page in your browser (one per conversation; sign-ins are remembered). Returns the page as text with numbered elements.",
            json!({"type": "object", "properties": {"url": {"type": "string"}}, "required": ["url"]}),
        ),
        spec(
            "browser_click",
            "Click an element of the current page by its number.",
            json!({"type": "object", "properties": {"ref": r}, "required": ["ref"]}),
        ),
        spec(
            "browser_type",
            "Type text into a field (replacing its content), optionally pressing Enter. Not for passwords: use browser_login.",
            json!({"type": "object", "properties": {
                "ref": r, "text": {"type": "string"}, "submit": {"type": "boolean"}
            }, "required": ["ref", "text"]}),
        ),
        spec(
            "browser_press",
            "Press a key: Enter, Tab, Escape, Backspace, Space, ArrowUp/Down/Left/Right, PageUp, PageDown.",
            json!({"type": "object", "properties": {"key": {"type": "string"}}, "required": ["key"]}),
        ),
        spec(
            "browser_scroll",
            "Scroll the page down or up.",
            json!({"type": "object", "properties": {"down": {"type": "boolean"}}, "required": ["down"]}),
        ),
        spec("browser_back", "Go back to the previous page.", json!({"type": "object", "properties": {}})),
        spec("browser_snapshot", "Read the current page again.", json!({"type": "object", "properties": {}})),
        spec(
            "browser_screenshot",
            "Show the user a screenshot of the current page (you get a short note, not the image).",
            json!({"type": "object", "properties": {}}),
        ),
        spec(
            "browser_login",
            "Sign in on the current page's sign-in form with a credential from the vault. Without `secret`, a stored sign-in for this site is used, or the user is asked to enter one in a secure form. You never see the values.",
            json!({"type": "object", "properties": {
                "secret": {"type": "string", "description": "Vault secret id, if you have one"},
                "name": {"type": "string", "description": "Service name shown to the user, e.g. GitHub"}
            }}),
        ),
        spec(
            "browser_close",
            "Close your browser. Sign-ins stay saved for next time.",
            json!({"type": "object", "properties": {}}),
        ),
    ]
}

pub fn is_browser_tool(name: &str) -> bool {
    name.starts_with("browser_")
}

pub const PROMPT: &str = "\n\nBrowser: browser_open shows a page as text and numbered elements; act with \
browser_click/browser_type by number and read the returned view. When a page asks you to sign in, call \
browser_login (never type passwords or ask for them in chat). Values shown as •••• are hidden from you on purpose.";

/// Text for the model.
fn render(v: &PageView, reopened: bool) -> String {
    let mut out = String::new();
    if reopened {
        out.push_str("(The previous browser had closed; this is a new one. Saved sign-ins are kept.)\n");
    }
    out.push_str(&format!("URL: {}\nTitle: {}\n", v.url, v.title));
    if v.login_form {
        out.push_str("This page has a sign-in form: use browser_login.\n");
    }
    out.push_str("\nElements:\n");
    for e in &v.elements {
        out.push_str(&format!("[{}] {} \"{}\"", e.r#ref, e.role, e.name));
        if let Some(val) = &e.value {
            out.push_str(&format!(" = \"{val}\""));
        }
        out.push('\n');
    }
    out.push_str("\nText:\n");
    out.push_str(&v.text);
    out
}

pub async fn call(
    browsers: &Browsers,
    vault: &VaultClient,
    conv: &Conversation,
    name: &str,
    args: &Value,
) -> Result<String> {
    if !browsers.configured() {
        bail!("no browser service is configured on this server");
    }
    let r = || args.get("ref").and_then(Value::as_u64).map(|r| r as u32).context("ref is required");
    let action = match name {
        "browser_open" => Action::Navigate {
            url: args.get("url").and_then(Value::as_str).context("url is required")?.to_string(),
        },
        "browser_click" => Action::Click { r#ref: r()? },
        "browser_type" => Action::Type {
            r#ref: r()?,
            text: args.get("text").and_then(Value::as_str).context("text is required")?.to_string(),
            submit: args.get("submit").and_then(Value::as_bool).unwrap_or(false),
        },
        "browser_press" => Action::Press {
            key: args.get("key").and_then(Value::as_str).context("key is required")?.to_string(),
        },
        "browser_scroll" => {
            Action::Scroll { down: args.get("down").and_then(Value::as_bool).unwrap_or(true) }
        }
        "browser_back" => Action::Back,
        "browser_snapshot" => Action::Snapshot,
        "browser_screenshot" => {
            let shot = browsers.screenshot(conv.id).await?;
            conv.show_image("image/jpeg", &shot.jpeg_base64).await;
            return Ok("The screenshot is shown to the user.".into());
        }
        "browser_close" => {
            browsers.close(conv.id).await;
            return Ok("Closed the browser.".into());
        }
        "browser_login" => return login(browsers, vault, conv, args).await,
        other => bail!("unknown tool {other}"),
    };
    let (view, reopened) = browsers.act(conv.id, &action).await?;
    Ok(render(&view, reopened))
}

async fn login(
    browsers: &Browsers,
    vault: &VaultClient,
    conv: &Conversation,
    args: &Value,
) -> Result<String> {
    #[derive(Deserialize)]
    struct A {
        #[serde(default)]
        secret: Option<String>,
        #[serde(default)]
        name: Option<String>,
    }
    let a: A = serde_json::from_value(args.clone()).context("invalid arguments")?;
    let form = browsers.login_form(conv.id).await?;
    if form.origin.is_empty() {
        bail!("open the sign-in page first");
    }
    let secret = match a.secret.as_deref().map(str::parse::<Uuid>) {
        Some(Ok(id)) => id,
        Some(Err(_)) => bail!("secret must be a vault secret id"),
        None => {
            let stored: Vec<_> = vault
                .list()
                .await?
                .into_iter()
                .filter(|s| s.kind == SecretKind::Login && s.origin == form.origin)
                .collect();
            match stored.as_slice() {
                [one] => one.id,
                [] => {
                    let host = form.origin.split("://").nth(1).unwrap_or(&form.origin).to_string();
                    let request = RequestKind::Credential {
                        name: a.name.clone().unwrap_or_else(|| host.clone()),
                        origin: form.origin.clone(),
                        purpose: format!("Sign in to {host} in the agent's browser."),
                        fields: vec![
                            CredentialField {
                                name: "username".into(),
                                label: "Username or email".into(),
                                secret: false,
                                optional: false,
                            },
                            CredentialField {
                                name: "password".into(),
                                label: "Password".into(),
                                secret: true,
                                optional: false,
                            },
                            CredentialField {
                                name: "totp".into(),
                                label: "One-time code secret (TOTP)".into(),
                                secret: true,
                                optional: true,
                            },
                        ],
                        secret_kind: SecretKind::Login,
                    };
                    match conv.ask(request).await {
                        Some(Answer::Stored(id)) => id,
                        Some(_) => return Ok("The user declined to sign in.".into()),
                        None => bail!("cancelled"),
                    }
                }
                many => {
                    let options: Vec<String> = many.iter().map(|s| s.name.clone()).collect();
                    let q = RequestKind::Choice {
                        question: format!("Which sign-in should I use on {}?", form.origin),
                        options: options.clone(),
                    };
                    match conv.ask(q).await {
                        Some(Answer::Chosen(i)) if i < many.len() => many[i].id,
                        Some(_) => return Ok("The user did not choose a sign-in.".into()),
                        None => bail!("cancelled"),
                    }
                }
            }
        }
    };
    let view = browsers.login(conv.id, secret).await?;
    let mut out = format!(
        "Signed in from the vault (secret {secret}) in {} step(s): {}.\n",
        view.filled.len(),
        view.filled.join(", then ")
    );
    if view.login_form {
        out.push_str(
            "The page still shows a sign-in form: the sign-in may have failed. Check the text below.\n",
        );
    }
    out.push('\n');
    out.push_str(&render(&view, false));
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use agent_proto::browser::Element;

    #[test]
    fn renders_elements_and_values() {
        let v = PageView {
            url: "https://x.com/".into(),
            title: "X".into(),
            text: "Hello".into(),
            elements: vec![
                Element { r#ref: 1, role: "textbox".into(), name: "Email".into(), value: Some("a@b".into()) },
                Element { r#ref: 2, role: "button".into(), name: "Go".into(), value: None },
            ],
            login_form: true,
            filled: vec![],
        };
        let s = render(&v, false);
        assert!(s.contains("[1] textbox \"Email\" = \"a@b\""));
        assert!(s.contains("[2] button \"Go\"\n"));
        assert!(s.contains("browser_login"));
    }
}
