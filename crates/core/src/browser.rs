//! Browser tools. One browser per conversation, opened on first use and
//! closed by browser-hub when idle (its sign-in state is kept in the vault, so
//! a new browser picks up where the old one left off).
//!
//! The agent sees pages as text with numbered elements. Sign-ins are filled
//! from the vault by browser-hub; the agent picks or asks for a credential
//! and never sees its values.

use std::{
    collections::HashMap,
    sync::{Arc, Weak},
    time::Duration,
};

use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::sync::Mutex;
use unum_proto::{
    browser::{Action, LoginField, PageView, Screenshot, ViewerPacket, ViewerReply},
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
mod backend;
use backend::Backend;
pub(crate) use backend::Mode;

/// Only a user cancellation or a stopped turn should abort subsequent tools.
#[derive(Debug)]
pub struct HandoffCancelled;

impl std::fmt::Display for HandoffCancelled {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("browser handoff cancelled; stop and do not retry")
    }
}

impl std::error::Error for HandoffCancelled {}

fn handoff_result(answer: Result<Option<Answer>, tokio::time::error::Elapsed>, stopped: bool) -> Result<()> {
    match answer {
        Ok(Some(Answer::Done)) => Ok(()),
        Ok(Some(Answer::Dismissed | Answer::Denied)) => Err(HandoffCancelled.into()),
        Ok(None) if stopped => Err(HandoffCancelled.into()),
        Err(_) => bail!("browser handoff expired"),
        _ => bail!("browser handoff ended without returning control"),
    }
}

// Dropping the ask future also dismisses its card on connected clients.
async fn ask_while_open(session: &Session, conv: &Conversation, request: RequestKind) -> Option<Answer> {
    tokio::select! {
        biased;
        _ = session.wait_closed() => None,
        answer = conv.ask(request) => answer,
    }
}

#[derive(Default)]
struct Sessions {
    active: HashMap<Uuid, Arc<Session>>,
    // Close, idle eviction and replacement detach a session before its last
    // save. Include every outstanding handle in reset, without extending its life.
    live: Vec<Weak<Session>>,
}

#[derive(Clone)]
pub struct Browsers {
    services: Option<Arc<Services>>,
    vault: ::vault::BrowserVault,
    sessions: Arc<Mutex<Sessions>>,
}
impl Browsers {
    fn new(backend: Option<Backend>, vault: ::vault::BrowserVault, idle: Duration) -> Self {
        let this = Self {
            services: backend.map(|backend| {
                Arc::new(match backend {
                    Backend::Cdp(url) => Services::new(url, vault.clone()),
                    Backend::Embedded(host) => Services::embedded(host, vault.clone()),
                })
            }),
            vault,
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
                        .active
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
    pub(crate) fn capture_service(&self) -> Result<&Services> {
        self.services.as_deref().context("Capsule capture needs an isolated renderer")
    }
    pub fn configured(&self) -> bool {
        self.services.is_some()
    }
    async fn existing(&self, conv: Uuid) -> Result<Arc<Session>> {
        self.sessions
            .lock()
            .await
            .active
            .get(&conv)
            .filter(|s| !s.disconnected())
            .cloned()
            .context("browser closed")
    }
    async fn session(&self, conv: Uuid) -> Result<(Arc<Session>, bool)> {
        let mut sessions = self.sessions.lock().await;
        if let Some(s) = sessions.active.get(&conv)
            && !s.disconnected()
        {
            return Ok((s.clone(), false));
        }
        let services = self.services.clone().context("browser not configured")?;
        let session =
            Arc::new(tokio::time::timeout(Duration::from_secs(120), Session::open(services)).await??);
        sessions.live.retain(|s| s.strong_count() > 0);
        sessions.live.push(Arc::downgrade(&session));
        let replaced = sessions.active.insert(conv, session.clone()).is_some();
        Ok((session, replaced))
    }
    pub async fn act(&self, conv: Uuid, action: &Action) -> Result<(PageView, bool)> {
        let (session, replaced) = self.session(conv).await?;
        Ok((session.act(action.clone()).await?, replaced))
    }
    pub(crate) async fn outline(&self, conv: Uuid) -> Result<String> {
        let rows = self.existing(conv).await?.document().await?;
        render_outline(&rows)
    }
    pub(crate) async fn document(&self, conv: Uuid) -> Result<String> {
        Ok(self.existing(conv).await?.document().await?.to_string())
    }
    pub async fn screenshot(&self, conv: Uuid) -> Result<Screenshot> {
        self.session(conv).await?.0.screenshot().await
    }
    pub async fn viewer(&self, conv: Uuid, device: Uuid, packet: ViewerPacket) -> Result<ViewerReply> {
        self.existing(conv).await?.viewer(device, packet).await
    }

    async fn help(&self, conv: &Conversation) -> Result<String> {
        let session = self.existing(conv.id).await.context("open a website first")?;
        let result = self.run_handoff(conv, &session).await;
        if result.is_err() {
            // The idle reaper may already have removed or replaced this session.
            let mut sessions = self.sessions.lock().await;
            if sessions.active.get(&conv.id).is_some_and(|s| Arc::ptr_eq(s, &session)) {
                sessions.active.remove(&conv.id);
                drop(sessions);
                // Finish disposal even if the turn is stopped during close.
                let _ = tokio::spawn(async move { session.close().await }).await;
            }
        }
        result
    }

    async fn run_handoff(&self, conv: &Conversation, session: &Arc<Session>) -> Result<String> {
        let h = session
            .handoff()
            .await
            .map_err(|_| anyhow::anyhow!("could not hand over this page; open the website first"))?;
        let request =
            RequestKind::BrowserHelp { conversation: conv.id, origin: h.origin, public_key: h.public_key };
        let answer =
            tokio::time::timeout(Duration::from_secs(600), ask_while_open(session, conv, request)).await;
        // Dropping ask on timeout cancels just this request, not other pending requests.
        handoff_result(answer, *conv.stop_signal().borrow())?;
        // Never reinterpret losing the original session as success.
        let current = self.existing(conv.id).await?;
        anyhow::ensure!(Arc::ptr_eq(session, &current), "browser closed");
        let v = session.act(Action::Snapshot).await?;
        Ok(format!("Control returned. Verify the outcome before continuing.\n{}", render(&v, false)))
    }

    pub async fn reset(&self) -> Result<(), ::vault::ApiError> {
        // Session::open uses the same lock. No new context can restore state
        // between revoking old writers and committing the Vault deletion.
        let mut sessions = self.sessions.lock().await;
        let live: Vec<_> = sessions.live.iter().filter_map(Weak::upgrade).collect();
        futures::future::join_all(live.iter().map(|s| s.discard())).await;
        sessions.active.clear();
        sessions.live.clear();
        self.vault.reset().await
    }

    pub async fn close(&self, conv: Uuid) {
        let session = self.sessions.lock().await.active.remove(&conv);
        if let Some(s) = session {
            s.close().await;
        }
    }
}

fn spec(name: &'static str, description: &'static str, parameters: Value) -> ToolSpec {
    ToolSpec {
        kind: "function",
        function: FunctionSpec { name: name.into(), description: description.into(), parameters },
    }
}

pub fn specs() -> Vec<ToolSpec> {
    let r = json!({"type": "integer", "description": "Element number from the page view or browser.document() element.ref"});
    vec![
        spec(
            "browser_open",
            "Open a web page in your browser (one per conversation; sign-ins are remembered). Returns the page as text with numbered elements.",
            json!({"type": "object", "properties": {"url": {"type": "string"}}, "required": ["url"]}),
        ),
        spec(
            "browser_click",
            "Click a live element by ref from the page or detached DOM.",
            json!({"type": "object", "properties": {"ref": r}, "required": ["ref"]}),
        ),
        spec(
            "browser_type",
            "Type text into a field (replacing its content), optionally pressing Enter. Never type secrets. Use browser_fill_secret or browser_enter_code.",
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
        spec(
            "browser_snapshot",
            "Read the page. Default: numbered controls and text. Use format dom for missing controls or ambiguous labels; inspect parent relationships and use the same ref for real actions.",
            json!({"type": "object", "properties": {"format":{"type":"string","enum":["text","dom"]}}}),
        ),
        spec(
            "browser_screenshot",
            "Show the user a screenshot of the current page (you get a short note, not the image).",
            json!({"type": "object", "properties": {}}),
        ),
        spec(
            "browser_fill_secret",
            "Fill one selected field from a saved sign-in without submitting. Omit secret to select or save a login for this origin. Reuse the returned ID on the next field. Passwords require a password input.",
            json!({"type":"object","properties":{"ref":r,"field":{"type":"string","enum":["username","password"]},"secret":{"type":"string"},"name":{"type":"string","description":"Short service name"}},"required":["ref","field"]}),
        ),
        spec(
            "browser_enter_code",
            "Request a one-time code privately, then fill without submitting. List the field number or each separate digit box in order. Never pass the code itself.",
            json!({"type":"object","properties":{"refs":{"type":"array","items":r,"minItems":1,"maxItems":12,"uniqueItems":true}},"required":["refs"]}),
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

pub const PROMPT: &str = "\n\nBrowser: use numbered refs: browser_click({ref}), browser_type({ref,text}). For missing or ambiguous targets use browser_snapshot({format:'dom'}). Filling a field may advance the page. The user chooses between alternative sign-in methods.\n";

// Parent ref rather than indentation keeps the output linear even on deep pages.
fn render_outline(rows: &Value) -> Result<String> {
    use std::fmt::Write;
    let rows = rows.as_array().context("invalid document")?;
    let mut out =
        String::from("DOM: [ref] tag, parent ref, attributes. Quoted text belongs to its parent.\n");
    for row in rows {
        let parent = row[0].as_u64().and_then(|i| rows.get(i as usize)).and_then(|r| r[3].as_u64());
        if row[1] == "#text" {
            writeln!(out, "parent={} text={}", parent.context("missing text parent")?, row[2])?;
            continue;
        }
        if let Some(id) = row[3].as_u64() {
            write!(out, "[{id}] ")?;
        }
        out.push_str(row[1].as_str().context("invalid tag")?);
        if let Some(id) = parent {
            write!(out, " parent={id}")?;
        }
        if let Some(attrs) = row.get(4) {
            write!(out, " {attrs}")?;
        }
        out.push('\n');
    }
    Ok(out)
}

/// Text for the model.
fn render(v: &PageView, reopened: bool) -> String {
    let mut out = String::new();
    if reopened {
        out.push_str("(The previous browser had closed; this is a new one. Saved sign-ins are kept.)\n");
    }
    out.push_str(&format!("URL: {}\nTitle: {}\n", v.url, v.title));
    out.push_str("\nElements (numbers in brackets are ref):\n");
    for e in &v.elements {
        out.push_str(&format!("[{}] {} \"{}\"", e.r#ref, e.role, e.name));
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
    let r = || serde_json::from_value::<u32>(args["ref"].clone()).context("ref is required");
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
        "browser_fill_secret" => return fill_secret(browsers, vault, conv, args).await,
        "browser_enter_code" => {
            let refs: Vec<u32> = serde_json::from_value(args["refs"].clone())?;
            let session = browsers.existing(conv.id).await?;
            let challenge = session.code_challenge(&refs).await?;
            let request =
                RequestKind::Verification { origin: challenge.origin, public_key: challenge.public_key };
            let answer =
                tokio::time::timeout(Duration::from_secs(180), ask_while_open(&session, conv, request)).await;
            let code = match answer {
                Ok(Some(Answer::Verification(code))) => code,
                Err(_) => {
                    bail!("code request expired")
                }
                _ => return Ok("Code declined. Stop signing in.".into()),
            };
            return Ok(render(&session.enter_code(&code).await?, false));
        }
        other => bail!("unknown tool {other}"),
    };
    let (view, reopened) = browsers.act(conv.id, &action).await?;
    Ok(render(&view, reopened))
}

async fn fill_secret(
    browsers: &Browsers,
    vault: &Vault,
    conv: &Conversation,
    args: &Value,
) -> Result<String> {
    #[derive(Deserialize)]
    struct A {
        secret: Option<Uuid>,
        name: Option<String>,
        r#ref: u32,
        field: LoginField,
    }
    let a: A = serde_json::from_value(args.clone()).context("invalid arguments")?;
    let session = browsers.existing(conv.id).await?;
    let origin = session.origin().await?;
    let secret = match a.secret {
        Some(id) => id,
        None => {
            let stored: Vec<_> = vault
                .list()
                .await?
                .into_iter()
                .filter(|s| s.kind == SecretKind::Login && s.origin == origin)
                .collect();
            match stored.as_slice() {
                [one] => one.id,
                [] => {
                    let host = origin.strip_prefix("https://").unwrap_or(&origin).to_string();
                    let request = RequestKind::Credential {
                        name: a.name.unwrap_or(host),
                        origin: origin.clone(),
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
                    match ask_while_open(&session, conv, request).await {
                        Some(Answer::Stored(id)) => id,
                        Some(_) => return Ok("The user declined to sign in.".into()),
                        None => bail!("cancelled"),
                    }
                }
                many => {
                    let q = RequestKind::AccountChoice {
                        origin: origin.clone(),
                        accounts: many.iter().map(|s| s.name.clone()).collect(),
                    };
                    match ask_while_open(&session, conv, q).await {
                        Some(Answer::Chosen(i)) if i < many.len() => many[i].id,
                        Some(_) => return Ok("The user did not choose a sign-in.".into()),
                        None => bail!("cancelled"),
                    }
                }
            }
        }
    };
    let view = session.fill_secret(a.r#ref, secret, a.field).await?;
    Ok(format!("Filled from secret {secret}.\n{}", render(&view, false)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use unum_proto::browser::Element;

    #[tokio::test]
    async fn reset_clears_persisted_state_without_cdp() -> Result<()> {
        use unum_proto::browser::{BrowserState, SiteState};
        let dir = tempfile::tempdir()?;
        let (_, vault) = Vault::open(dir.path().into(), None, None).await?;
        let browsers = Browsers::new(None, vault.clone(), Duration::ZERO);
        let site = "example.org";
        vault
            .put_state(SiteState {
                site: site.into(),
                state: BrowserState { cookies: vec![json!({"name":"test"})], ..Default::default() },
            })
            .await?;
        assert_eq!(vault.get_state(site).await?.cookies.len(), 1);
        browsers.reset().await?;
        assert!(vault.get_state(site).await?.cookies.is_empty());
        browsers.reset().await?;
        Ok(())
    }

    #[tokio::test]
    async fn reset_disposes_active_and_detached_sessions_before_reopening() -> Result<()> {
        use axum::{
            Json, Router,
            extract::ws::{Message, WebSocketUpgrade},
            routing::{any, get},
        };
        use tokio::sync::Semaphore;

        // Pause the mock Chromium at each disposal so the race is deterministic.
        let disposing = Arc::new(Semaphore::new(0));
        let resume = Arc::new(Semaphore::new(0));
        let (started, release) = (disposing.clone(), resume.clone());
        let cdp = Router::new()
            .route(
                "/json/version",
                get(|| async {
                    Json(json!({"webSocketDebuggerUrl":"ws://localhost/devtools/browser/test"}))
                }),
            )
            .route(
                "/devtools/{*path}",
                any(move |ws: WebSocketUpgrade| async move {
                    ws.on_upgrade(move |mut socket| async move {
                        while let Some(Ok(Message::Text(msg))) = socket.recv().await {
                            let req: Value = serde_json::from_str(&msg).unwrap();
                            let result = match req["method"].as_str().unwrap() {
                                "Target.createBrowserContext" => json!({"browserContextId":"ctx"}),
                                "Target.createTarget" => json!({"targetId":"page"}),
                                "Target.disposeBrowserContext" => {
                                    started.add_permits(1);
                                    release.acquire().await.unwrap().forget();
                                    json!({})
                                }
                                _ => json!({}),
                            };
                            let reply = json!({"id":req["id"],"result":result});
                            if socket.send(Message::Text(reply.to_string().into())).await.is_err() {
                                break;
                            }
                        }
                    })
                }),
            );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let url = format!("http://{}", listener.local_addr()?);
        let server = tokio::spawn(async move { axum::serve(listener, cdp).await.unwrap() });
        let dir = tempfile::tempdir()?;
        let (_, vault) = Vault::open(dir.path().into(), None, None).await?;
        let browsers = Browsers::new(Some(Backend::Cdp(url)), vault, Duration::from_secs(600));
        let id = Uuid::new_v4();
        let (old, _) = browsers.session(id).await?;
        // Same window as the idle reaper between extraction and close.
        browsers.sessions.lock().await.active.remove(&id);
        let (current, _) = browsers.session(id).await?;
        let other = browsers.clone();
        let reset = tokio::spawn(async move { other.reset().await });
        tokio::time::timeout(Duration::from_secs(5), disposing.acquire_many(2)).await??.forget();
        let opening = browsers.session(id);
        tokio::pin!(opening);
        assert!(futures::poll!(&mut opening).is_pending());
        assert!(browsers.sessions.try_lock().is_err());
        resume.add_permits(2);
        reset.await??;
        tokio::time::timeout(Duration::from_secs(1), old.wait_closed()).await?;
        assert!(current.act(Action::Snapshot).await.is_err());
        let (fresh, replaced) = opening.await?;
        assert!(!replaced);
        assert_ne!(fresh.id, old.id);
        assert_ne!(fresh.id, current.id);
        server.abort();
        Ok(())
    }

    #[test]
    fn handoff_only_stops_on_cancellation() {
        for answer in [Some(Answer::Dismissed), Some(Answer::Denied)] {
            assert!(handoff_result(Ok(answer), false).unwrap_err().is::<HandoffCancelled>());
        }
        assert!(handoff_result(Ok(None), true).unwrap_err().is::<HandoffCancelled>());
        for answer in [None, Some(Answer::ConnectionFailed)] {
            assert!(!handoff_result(Ok(answer), false).unwrap_err().is::<HandoffCancelled>());
        }
        handoff_result(Ok(Some(Answer::Done)), false).unwrap();
    }

    #[tokio::test]
    async fn expired_handoff_is_a_tool_error() {
        let answer = tokio::time::timeout(Duration::ZERO, std::future::pending()).await;
        let error = handoff_result(answer, false).unwrap_err();
        assert!(!error.is::<HandoffCancelled>());
        assert!(error.to_string().contains("expired"));
    }

    #[test]
    fn outline_uses_live_parent_numbers_and_escapes_text() -> Result<()> {
        let page = render_outline(
            &json!([[-1,"html",null,99],[0,"body",null,55],[1,"div",null,30,{"class":"pick"}],[2,"#text","Hi\n[1]",null]]),
        )?;
        assert!(page.contains(r#"[30] div parent=55 {"class":"pick"}"#));
        assert!(page.contains(r#"parent=30 text="Hi\n[1]""#));
        Ok(())
    }

    #[test]
    fn renders_elements() {
        let v = PageView {
            url: "https://x.com/".into(),
            title: "X".into(),
            text: "Hello".into(),
            elements: vec![
                Element { r#ref: 1, role: "textbox".into(), name: "Email".into() },
                Element { r#ref: 2, role: "button".into(), name: "Go".into() },
            ],
        };
        let s = render(&v, false);
        assert!(s.contains("[1] textbox \"Email\""));
        assert!(s.contains("[2] button \"Go\"\n"));
    }
}
