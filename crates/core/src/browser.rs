//! Browser tools. One browser per conversation, opened on first use and
//! closed by browser-hub when idle (its sign-in state is kept in the vault, so
//! a new browser picks up where the old one left off).
//!
//! The agent sees pages as text with numbered elements. Sign-ins are filled
//! from the vault by browser-hub; the agent picks or asks for a credential
//! and never sees its values.

use std::{collections::HashMap, sync::Arc, time::Duration};

use agent_proto::{
    browser::{
        Action, Handoff, LoginForm, LoginRequest, PageView, Screenshot, SessionInfo, ViewerPacket,
        ViewerReply,
    },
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
    // Only while the user has control. Never replace the chat browser.
    preset_viewers: Arc<std::sync::Mutex<HashMap<Uuid, Uuid>>>,
}

impl Browsers {
    pub fn new(base: String, token: String) -> Self {
        Self {
            http: reqwest::Client::builder().timeout(Duration::from_secs(120)).build().expect("http client"),
            base: base.trim_end_matches('/').to_string(),
            token,
            sessions: Arc::default(),
            preset_viewers: Arc::default(),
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

    async fn login(&self, conv: Uuid, secret: Uuid, sealed_code: Option<Vec<u8>>) -> Result<PageView> {
        let body = LoginRequest { secret, sealed_code };
        Ok(self
            .call(conv, |id| self.http.post(format!("{}/sessions/{id}/login", self.base)).json(&body))
            .await?
            .0)
    }

    pub async fn viewer(&self, conv: Uuid, device: Uuid, packet: ViewerPacket) -> Result<ViewerReply> {
        let preset = self.preset_viewers.lock().unwrap().get(&conv).copied();
        let id = match preset {
            Some(id) => id,
            None => *self.sessions.lock().await.get(&conv).context("browser closed")?,
        };
        let (_, reply) = self
            .send(self.http.post(format!("{}/sessions/{id}/viewer/{device}", self.base)).json(&packet))
            .await?;
        reply.context("browser closed")
    }

    async fn help(&self, conv: &Conversation, args: &Value) -> Result<String> {
        let field = |k: &str| {
            args.get(k)
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty() && s.len() <= 1000)
                .map(str::to_owned)
                .context("give a short reason and resume plan")
        };
        let (reason, resume) = (field("reason")?, field("resume")?);
        let id = *self.sessions.lock().await.get(&conv.id).context("open a website first")?;
        let handoff =
            self.send::<Handoff>(self.http.post(format!("{}/sessions/{id}/handoff", self.base))).await;
        let Ok((_, Some(h))) = handoff else {
            self.close(conv.id).await;
            bail!("could not hand over this page; open the website first")
        };
        let request = RequestKind::BrowserHelp {
            conversation: conv.id,
            origin: h.origin,
            reason,
            resume,
            public_key: h.public_key,
        };
        let answer = tokio::time::timeout(Duration::from_secs(600), conv.ask(request)).await;
        if !matches!(answer, Ok(Some(Answer::Done))) {
            conv.cancel_requests();
            self.close(conv.id).await;
            bail!("the user cancelled or the handoff expired; stop and do not retry")
        }
        // Never reinterpret losing the original session as success.
        let (_, v) = self
            .send::<PageView>(
                self.http.post(format!("{}/sessions/{id}/act", self.base)).json(&Action::Snapshot),
            )
            .await?;
        Ok(format!(
            "Control returned. Verify the outcome before continuing.\n{}",
            render(&v.context("browser closed")?, false)
        ))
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

/// Not in the conversation session map: no inherited login, no automatic reopen.
pub(crate) struct Preset {
    hub: Browsers,
    id: Uuid,
}
impl Browsers {
    pub(crate) async fn preset(&self, grant: &agent_proto::runtime::BrowserGrant) -> Result<Preset> {
        let (_, info) =
            self.send::<SessionInfo>(self.http.post(format!("{}/presets", self.base)).json(grant)).await?;
        Ok(Preset { hub: self.clone(), id: info.context("browser presets unavailable")?.id })
    }
}
struct ViewerRoute<'a>(&'a Browsers, Uuid);
impl Drop for ViewerRoute<'_> {
    fn drop(&mut self) {
        self.0.preset_viewers.lock().unwrap().remove(&self.1);
    }
}
impl Preset {
    pub(crate) async fn help(&self, conv: &Conversation, reason: &str, resume: &str) -> Result<Value> {
        anyhow::ensure!(
            !reason.trim().is_empty() && !resume.trim().is_empty() && reason.len() + resume.len() <= 1000,
            "give a short reason and resume plan"
        );
        let (_, info) = self
            .hub
            .send::<Handoff>(self.hub.http.post(format!("{}/sessions/{}/handoff", self.hub.base, self.id)))
            .await?;
        let info = info.context("preset closed")?;
        self.hub.preset_viewers.lock().unwrap().insert(conv.id, self.id);
        let _route = ViewerRoute(&self.hub, conv.id);
        let answer = tokio::time::timeout(
            Duration::from_secs(540),
            conv.ask(RequestKind::BrowserHelp {
                conversation: conv.id,
                origin: info.origin,
                public_key: info.public_key,
                reason: format!("Mini-app (pointer only). Do not enter private information. {reason}"),
                resume: resume.into(),
            }),
        )
        .await;
        if !matches!(answer, Ok(Some(Answer::Done))) {
            conv.cancel_requests();
            bail!("browser handoff cancelled or expired; do not retry")
        }
        Ok(Value::Null)
    }
    pub(crate) async fn transfer(
        &self,
        step: &agent_proto::runtime::BrowserStep,
        data: Option<String>,
    ) -> Result<Value> {
        let hub = &self.hub;
        let (_, value) = hub
            .send(
                hub.http
                    .post(format!("{}/presets/{}/transfer", hub.base, self.id))
                    .json(&agent_proto::runtime::PresetAction { step: step.clone(), data }),
            )
            .await?;
        value.context("preset closed")
    }
    pub(crate) async fn step(&self, step: &agent_proto::runtime::BrowserStep) -> Result<Value> {
        let hub = &self.hub;
        let (_, value) =
            hub.send(hub.http.post(format!("{}/presets/{}", hub.base, self.id)).json(step)).await?;
        value.context("preset closed")
    }
}
impl Drop for Preset {
    fn drop(&mut self) {
        let req = self
            .hub
            .http
            .delete(format!("{}/sessions/{}", self.hub.base, self.id))
            .bearer_auth(&self.hub.token);
        tokio::spawn(async move {
            let _ = req.send().await;
        });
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
                "name": {"type": "string", "description": "Service name shown to the user, e.g. GitHub"},
                "purpose": {"type":"string", "description":"In the user's language, explain what they asked for that requires signing in, and what you will do next. No secrets."}
            }, "required":["purpose"]}),
        ),
        spec(
            "browser_request_help",
            "Pause and let the user operate the current website. Explain the specific action needed and what you will do after they return control, in their language. No secrets.",
            json!({"type":"object","properties":{"reason":{"type":"string"},"resume":{"type":"string"}},"required":["reason","resume"]}),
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
browser_click/browser_type by number and read the returned view. When the user wants direct control or a site requires a human step (including interactive sign-in), call browser_request_help on the current page. Wait for return, verify the page, and stop on cancellation. For a supported saved sign-in, use \
browser_login with a short task-specific purpose in the user's language. Explain why access is needed before calling it. The secure form handles one-time codes only when the site asks. Never request codes, passwords or setup keys in chat. If declined, stop. Verify the page before claiming success. Values shown as •••• are hidden from you on purpose.";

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
        "browser_request_help" => return browsers.help(conv, args).await,
        "browser_login" => return login(browsers, vault, conv, args).await,
        other => bail!("unknown tool {other}"),
    };
    let (view, reopened) = browsers.act(conv.id, &action).await?;
    Ok(render(&view, reopened))
}

/// Only offer methods actually shown on a verification page. Never turn
/// arbitrary page text into instructions or ask the model to choose a factor.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Method {
    Authenticator,
    Text,
    Email,
    Device,
}

fn contains_any(text: &str, terms: &[&str]) -> bool {
    terms.iter().any(|s| text.contains(s))
}

impl Method {
    fn detect(label: &str) -> Option<Self> {
        let s = label.to_lowercase();
        if contains_any(&s, &["authenticator", "authentication app", "인증 앱", "인증기", "totp"]) {
            Some(Self::Authenticator)
        } else if contains_any(&s, &["text message", "sms", "문자 메시지", "문자로"]) {
            Some(Self::Text)
        } else if contains_any(&s, &["email", "e-mail", "이메일"]) {
            Some(Self::Email)
        } else if contains_any(
            &s,
            &["google prompt", "tap yes", "approve on", "notification", "휴대전화에서", "휴대폰에서", "알림"],
        ) {
            Some(Self::Device)
        } else {
            None
        }
    }

    fn label(self) -> &'static str {
        match self {
            Self::Authenticator => "Authenticator app",
            Self::Text => "Text message",
            Self::Email => "Email",
            Self::Device => "Phone prompt",
        }
    }
}

fn methods(view: &PageView) -> Vec<(Method, u32)> {
    let heading = format!("{} {}", view.title, view.text).to_lowercase();
    if !contains_any(
        &heading,
        &[
            "verify",
            "verification",
            "two-factor",
            "2-step",
            "choose a way",
            "본인 확인",
            "인증 방법",
            "2단계",
        ],
    ) {
        return vec![];
    }
    let options: Vec<_> = view
        .elements
        .iter()
        .filter(|e| matches!(e.role.as_str(), "button" | "link" | "option"))
        .filter_map(|e| Some((Method::detect(&e.name)?, e.r#ref)))
        .collect();
    if options.len() < 2
        || options.iter().enumerate().any(|(i, (m, _))| options[..i].iter().any(|(other, _)| other == m))
    {
        return vec![];
    }
    options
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
        #[serde(default)]
        purpose: String,
    }
    let a: A = serde_json::from_value(args.clone()).context("invalid arguments")?;
    let form = browsers.login_form(conv.id).await?;
    if form.origin.is_empty() || !form.present {
        bail!("open the sign-in page first");
    }
    let purpose = match a.purpose.trim() {
        "" => "This page requires sign-in before I can continue your task.".to_owned(),
        p => p.to_string(),
    };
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
                        purpose: purpose.clone(),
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
                        ],
                        sign_in: true,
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
                        question: format!("{purpose}\nWhich account should I use on {}?", form.origin),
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
    let mut view = browsers.login(conv.id, secret, None).await?;
    let mut selected = None;
    let options = methods(&view);
    if view.verification_key.is_none()
        && !options.is_empty()
        && reqwest::Url::parse(&view.url)?.origin().ascii_serialization() == form.origin
    {
        let request = RequestKind::Choice {
            question: format!("{} needs to confirm it’s you. How would you like to verify?", form.origin),
            options: options.iter().map(|(method, _)| method.label().to_owned()).collect(),
        };
        let (method, target) = match conv.ask(request).await {
            Some(Answer::Chosen(i)) if i < options.len() => options[i],
            Some(_) => return Ok("The user declined verification. Stop signing in.".into()),
            None => bail!("cancelled"),
        };
        let (fresh, reopened) = browsers.act(conv.id, &Action::Snapshot).await?;
        if reopened
            || fresh.url != view.url
            || fresh.elements.iter().map(|e| &e.name).ne(view.elements.iter().map(|e| &e.name))
            || methods(&fresh) != options
            || reqwest::Url::parse(&fresh.url)?.origin().ascii_serialization() != form.origin
        {
            bail!("the verification page changed; check the current page before continuing");
        }
        selected = Some(method);
        let (mut next, reopened) = browsers.act(conv.id, &Action::Click { r#ref: target }).await?;
        if reopened {
            bail!("the browser closed; restart sign-in");
        }
        next.filled = view.filled;
        view = next;
    }
    if let Some(method) = selected {
        let mut current = browsers.login_form(conv.id).await?;
        if method == Method::Device && !current.needs_code {
            let prompt = RequestKind::Choice {
                question: format!(
                    "Check your phone for a sign-in from {}. Approve only if it matches your request, then check the result here.",
                    form.origin
                ),
                options: vec!["Check sign-in".into()],
            };
            match conv.ask(prompt).await {
                Some(Answer::Chosen(0)) => {}
                Some(_) => return Ok("User skipped the phone prompt. Stop signing in.".into()),
                None => bail!("cancelled"),
            }
            let (mut next, reopened) = browsers.act(conv.id, &Action::Snapshot).await?;
            if reopened {
                bail!("the browser closed; restart sign-in");
            }
            next.filled = view.filled;
            view = next;
            current = browsers.login_form(conv.id).await?;
        }
        if current.needs_code && current.origin == form.origin {
            let mut next = browsers.login(conv.id, secret, None).await?;
            next.filled.splice(0..0, view.filled);
            view = next;
        }
    }
    let mut attempts = 0;
    while let Some(public_key) = view.verification_key {
        if attempts >= 3 {
            bail!("verification is still required; stop and ask the user how to proceed");
        }
        let request = RequestKind::Verification {
            origin: form.origin.clone(),
            purpose: purpose.clone(),
            public_key,
            method: selected.map(|m| m.label().to_owned()),
            retry: attempts > 0,
        };
        let code = match conv.ask(request).await {
            Some(Answer::Verification(code)) => code,
            Some(_) => return Ok("The user declined verification. Stop signing in.".into()),
            None => bail!("cancelled"),
        };
        attempts += 1;
        let mut next = browsers.login(conv.id, secret, Some(code)).await?;
        view.filled.append(&mut next.filled);
        next.filled = view.filled;
        view = next;
    }
    let mut out = format!(
        "Submitted sign-in (secret {secret}) in {} step(s): {}.\n",
        view.filled.len(),
        view.filled.join(", then ")
    );
    if view.login_form {
        out.push_str(
            "The page still shows a sign-in form: the sign-in may have failed. Check the text below.\n",
        );
    }
    out.push('\n');
    out.push_str("Check the page below for positive evidence of sign-in. If still pending, explain what the user needs to do; never assume success from submission alone.\n");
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
            verification_key: None,
        };
        let s = render(&v, false);
        assert!(s.contains("[1] textbox \"Email\" = \"a@b\""));
        assert!(s.contains("[2] button \"Go\"\n"));
        assert!(s.contains("browser_login"));
    }
}
