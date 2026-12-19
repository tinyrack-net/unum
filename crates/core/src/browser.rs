//! Browser tools. One browser per conversation, opened on first use and
//! closed by browser-hub when idle (its sign-in state is kept in the vault, so
//! a new browser picks up where the old one left off).
//!
//! The agent sees pages as text with numbered elements. Sign-ins are filled
//! from the vault by browser-hub; the agent picks or asks for a credential
//! and never sees its values.

use std::{collections::HashMap, sync::Arc, time::Duration};

use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::sync::Mutex;
use unum_proto::{
    browser::{
        Action, CodeChallenge, EnterCode, LoginFields, LoginForm, PageView, Screenshot, ViewerPacket,
        ViewerReply,
    },
    client::{CredentialField, RequestKind},
    vault::SecretKind,
};
use uuid::Uuid;

use crate::{
    Vault,
    chat::{Answer, Conversation},
    llm::{FunctionSpec, ToolSpec},
};

use browser_hub::{Services, Session};
#[derive(Clone)]
pub struct Browsers {
    services: Option<Arc<Services>>,
    sessions: Arc<Mutex<HashMap<Uuid, Arc<Session>>>>,
}
impl Browsers {
    pub fn new(cdp: Option<String>, vault: ::vault::BrowserVault, idle: Duration) -> Self {
        let this = Self {
            services: cdp.filter(|url| !url.is_empty()).map(|url| Arc::new(Services::new(url, vault))),
            sessions: Default::default(),
        };
        if this.configured() {
            let sessions = this.sessions.clone();
            tokio::spawn(async move {
                loop {
                    tokio::time::sleep(Duration::from_secs(30)).await;
                    let stale: Vec<_> = sessions
                        .lock()
                        .await
                        .extract_if(|_, s| s.idle_for() > idle || s.disconnected())
                        .map(|(_, s)| s)
                        .collect();
                    for s in stale {
                        s.close().await;
                    }
                }
            });
        }
        this
    }
    pub fn configured(&self) -> bool {
        self.services.is_some()
    }
    async fn existing(&self, conv: Uuid) -> Result<Arc<Session>> {
        self.sessions.lock().await.get(&conv).filter(|s| !s.disconnected()).cloned().context("browser closed")
    }
    async fn session(&self, conv: Uuid) -> Result<(Arc<Session>, bool)> {
        let mut sessions = self.sessions.lock().await;
        if let Some(s) = sessions.get(&conv)
            && !s.disconnected()
        {
            return Ok((s.clone(), false));
        }
        let services = self.services.clone().context("browser not configured")?;
        let session =
            Arc::new(tokio::time::timeout(Duration::from_secs(120), Session::open(services)).await??);
        let replaced = sessions.insert(conv, session.clone()).is_some();
        Ok((session, replaced))
    }
    pub async fn act(&self, conv: Uuid, action: &Action) -> Result<(PageView, bool)> {
        let (session, replaced) = self.session(conv).await?;
        Ok((session.act(action.clone()).await?, replaced))
    }
    pub async fn screenshot(&self, conv: Uuid) -> Result<Screenshot> {
        self.session(conv).await?.0.screenshot().await
    }
    async fn login_form(&self, conv: Uuid, fields: LoginFields) -> Result<LoginForm> {
        self.session(conv).await?.0.login_form(fields).await
    }
    async fn login(&self, conv: Uuid, secret: Uuid, fields: LoginFields) -> Result<PageView> {
        self.session(conv).await?.0.login(secret, fields).await
    }
    async fn code_challenge(&self, conv: Uuid, r: u32) -> Result<CodeChallenge> {
        self.existing(conv).await.context("open a website first")?.code_challenge(r).await
    }
    async fn enter_code(&self, conv: Uuid, req: EnterCode) -> Result<PageView> {
        self.existing(conv).await.context("open a website first")?.enter_code(req).await
    }
    pub async fn viewer(&self, conv: Uuid, device: Uuid, packet: ViewerPacket) -> Result<ViewerReply> {
        self.existing(conv).await?.viewer(device, packet).await
    }

    async fn help(&self, conv: &Conversation) -> Result<String> {
        let session = self.existing(conv.id).await.context("open a website first")?;
        let Ok(h) = session.handoff().await else {
            self.close(conv.id).await;
            bail!("could not hand over this page; open the website first")
        };
        let request =
            RequestKind::BrowserHelp { conversation: conv.id, origin: h.origin, public_key: h.public_key };
        let answer = tokio::time::timeout(Duration::from_secs(600), conv.ask(request)).await;
        if !matches!(answer, Ok(Some(Answer::Done))) {
            conv.cancel_requests();
            self.close(conv.id).await;
            bail!("the user cancelled or the handoff expired; stop and do not retry")
        }
        // Never reinterpret losing the original session as success.
        let current = self.existing(conv.id).await?;
        anyhow::ensure!(Arc::ptr_eq(&session, &current), "browser closed");
        let v = session.act(Action::Snapshot).await?;
        Ok(format!("Control returned. Verify the outcome before continuing.\n{}", render(&v, false)))
    }

    pub async fn close(&self, conv: Uuid) {
        let session = self.sessions.lock().await.remove(&conv);
        if let Some(s) = session {
            s.close().await;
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
            "Fill the username and/or password shown on the current page from a vault sign-in and submit that step. One step per call: for a site that asks for the username and the password on separate pages, call it on each. Without `secret`, a stored sign-in for this site is used, or the user enters one in a secure form. Fields are found from the page's markup; name them by element number when they are not. You never see the values.",
            json!({"type": "object", "properties": {
                "secret": {"type": "string", "description": "Vault secret id, if you have one"},
                "name": {"type": "string", "description": "Service name shown to the user, e.g. GitHub"},
                "username_ref": r, "password_ref": r
            }}),
        ),
        spec(
            "browser_enter_code",
            "Ask the user for a one-time code (from an authenticator app, a text message, an email, a backup code...) in a secure form, and type it into the field `ref` of the current page. You never see the code. Submits the form unless `submit` is false.",
            json!({"type": "object", "properties": {"ref": r, "submit": {"type": "boolean"}}, "required": ["ref"]}),
        ),
        spec(
            "browser_request_help",
            "Pause and let the user operate the current website themselves, for steps you cannot do (a passkey or security key on their device, a CAPTCHA) or when they want direct control. Say in the chat what they should do there before calling it.",
            json!({"type": "object", "properties": {}}),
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
browser_click/browser_type by number and read the returned view. Sign in step by step from what the page shows: \
browser_login fills a username or password, browser_enter_code takes a one-time code. When a site offers several ways to verify, \
let the user choose with ask_user from the options the page lists, then click it. Steps you cannot do (a passkey or security key on \
their device, a CAPTCHA) or direct control go through browser_request_help. Before each request, tell the user briefly in the chat what is \
needed; the forms themselves carry no explanation. Never ask for codes, passwords or setup keys in chat. If declined, stop. Verify \
the page before claiming success. Values shown as •••• are hidden from you on purpose.";

/// Text for the model.
fn render(v: &PageView, reopened: bool) -> String {
    let mut out = String::new();
    if reopened {
        out.push_str("(The previous browser had closed; this is a new one. Saved sign-ins are kept.)\n");
    }
    out.push_str(&format!("URL: {}\nTitle: {}\n", v.url, v.title));
    if v.login_form {
        out.push_str("This page has a sign-in field: use browser_login.\n");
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
    vault: &Vault,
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
        "browser_request_help" => return browsers.help(conv).await,
        "browser_login" => return login(browsers, vault, conv, args).await,
        "browser_enter_code" => return enter_code(browsers, conv, r()?, args).await,
        other => bail!("unknown tool {other}"),
    };
    let (view, reopened) = browsers.act(conv.id, &action).await?;
    Ok(render(&view, reopened))
}

fn element(args: &Value, key: &str) -> Result<Option<u32>> {
    match args.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(v) => {
            v.as_u64().map(|r| Some(r as u32)).with_context(|| format!("{key} must be an element number"))
        }
    }
}

async fn login(browsers: &Browsers, vault: &Vault, conv: &Conversation, args: &Value) -> Result<String> {
    #[derive(Deserialize)]
    struct A {
        #[serde(default)]
        secret: Option<String>,
        #[serde(default)]
        name: Option<String>,
    }
    let a: A = serde_json::from_value(args.clone()).context("invalid arguments")?;
    let fields =
        LoginFields { username: element(args, "username_ref")?, password: element(args, "password_ref")? };
    let form = browsers.login_form(conv.id, fields).await?;
    if form.origin.is_empty() || !form.present {
        bail!(
            "no username or password field found on this page; open the sign-in page or name the fields by element number"
        );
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
                    let q = RequestKind::AccountChoice {
                        origin: form.origin.clone(),
                        accounts: many.iter().map(|s| s.name.clone()).collect(),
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
    let view = browsers.login(conv.id, secret, fields).await?;
    let mut out =
        format!("Filled {} from the vault (secret {secret}) and submitted.\n", view.filled.join(" and "));
    out.push_str(
        "Read the page below and continue: another sign-in step (browser_login), a way to verify (ask the user \
         which one with ask_user if there are several), a code (browser_enter_code), or something only the user \
         can do (browser_request_help). Never assume success from submission alone.\n\n",
    );
    out.push_str(&render(&view, false));
    Ok(out)
}

async fn enter_code(browsers: &Browsers, conv: &Conversation, r: u32, args: &Value) -> Result<String> {
    let submit = args.get("submit").and_then(Value::as_bool).unwrap_or(true);
    let challenge = browsers.code_challenge(conv.id, r).await?;
    let request = RequestKind::Verification { origin: challenge.origin, public_key: challenge.public_key };
    let sealed_code = match conv.ask(request).await {
        Some(Answer::Verification(code)) => code,
        Some(_) => return Ok("The user declined to enter a code. Stop signing in.".into()),
        None => bail!("cancelled"),
    };
    let view = browsers.enter_code(conv.id, EnterCode { sealed_code, submit }).await?;
    Ok(format!(
        "The user's code was entered{}. Check the page: if it rejected the code, tell the user and ask again.\n\n{}",
        if submit { " and submitted" } else { "" },
        render(&view, false)
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use unum_proto::browser::Element;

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
