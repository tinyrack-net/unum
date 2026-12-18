use super::*;
use agent_proto::runtime::{PageRequest, PresetAction, UploadPart};
use base64::{Engine, engine::general_purpose::STANDARD};
use reqwest::cookie::{CookieStore, Jar};

// Never give Chromium the cookie jar. In particular neither document.cookie nor
// CDP responses visible to callers carry a session token. One jar per origin.
#[derive(Default)]
pub(super) struct Transport {
    jars: StdMutex<HashMap<String, Arc<Jar>>>,
    protected: StdMutex<HashSet<String>>,
    challenge: Mutex<Option<(crypto_box::SecretKey, Instant)>>,
}
impl Scope {
    pub(super) async fn fetch(
        &self,
        shared: &Shared,
        raw: &str,
        form: Option<BTreeMap<String, String>>,
        upload: Option<UploadPart>,
    ) -> Result<PublicPage> {
        let url = Url::parse(raw)?;
        let origin = url.origin().ascii_serialization();
        let private = self.grant.login.is_some() && self.base.origin() == url.origin();
        let jar = private.then(|| self.transport.jars.lock().unwrap().entry(origin).or_default().clone());
        let cookie =
            jar.as_ref().and_then(|j| j.cookies(&url)).and_then(|v| v.to_str().ok().map(str::to_owned));
        let req = PageRequest { url: raw.into(), cookie, form, upload };
        let services = &shared.services;
        let mut page: PublicPage =
            if matches!(url.domain(), Some("fixture.invalid" | "other.invalid" | "assets.invalid"))
                && std::path::Path::new("/test/catalog.html").is_file()
            {
                fixture(&req).await?
            } else {
                services
                    .http
                    .post(format!("{}/browser/public", services.vault))
                    .bearer_auth(&services.vault_token)
                    .json(&req)
                    .send()
                    .await
                    .map_err(|_| anyhow!("transport unavailable"))?
                    .error_for_status()
                    .map_err(|_| anyhow!("request blocked or failed"))?
                    .json()
                    .await?
            };
        ensure!(
            self.bytes.fetch_add(page.body.len(), Ordering::Relaxed) + page.body.len() <= 24 * 1024 * 1024,
            "browser transfer limit"
        );
        let bytes = STANDARD.decode(&page.body)?;
        let mut protected = self.transport.protected.lock().unwrap();
        for header in page.cookies.drain(..) {
            if let Some(j) = &jar {
                if let Some((_, v)) = header.split(';').next().unwrap_or_default().split_once('=')
                    && !v.is_empty()
                {
                    protected.insert(v.to_owned());
                }
                ensure!(protected.len() < 128, "cookie limit");
                j.add_cookie_str(&header, &url);
            }
        }
        for secret in protected.iter().filter(|s| !s.is_empty()) {
            ensure!(
                !bytes.windows(secret.len()).any(|v| v == secret.as_bytes()),
                "sensitive browser response withheld"
            );
        }
        Ok(page)
    }
}
impl Session {
    pub async fn transfer(&self, action: PresetAction) -> Result<Value> {
        let _lock = self.agent_lock().await?;
        let scope = self.shared.preset.as_ref().context("not a preset")?;
        self.checked_frame(scope).await?;
        let mut upload = None;
        let mut fields = None;
        let mut download = false;
        let mut challenge = None;
        let url = match action.step {
            Step::Login | Step::Verify => {
                let g = scope.grant.login.as_ref().context("missing login grant")?;
                let origin = scope.base.origin().ascii_serialization();
                let mut pending = scope.transport.challenge.lock().await.take();
                if matches!(action.step, Step::Login) {
                    let v = self.shared.services.fill_values(g.account, &origin).await?;
                    let password = v.password.context("missing password")?;
                    let user = v.username.context("missing username")?;
                    scope.transport.protected.lock().unwrap().extend([password.clone(), user.clone()]);
                    fields =
                        Some(BTreeMap::from([(g.username.clone(), user), (g.password.clone(), password)]));
                    if g.verification.is_some() {
                        challenge = Some(crypto_box::SecretKey::generate(&mut crypto_box::aead::OsRng));
                    }
                    g.url.clone()
                } else {
                    let (key, issued) = pending.take().context("no pending verification")?;
                    ensure!(issued.elapsed() < Duration::from_secs(180), "verification expired");
                    let sealed = STANDARD.decode(action.data.context("encrypted verification required")?)?;
                    let plain = key.unseal(&sealed).map_err(|_| anyhow!("invalid encrypted verification"))?;
                    ensure!(
                        (4..=12).contains(&plain.len()) && plain.iter().all(u8::is_ascii_alphanumeric),
                        "invalid code"
                    );
                    let code = String::from_utf8(plain)?;
                    scope.transport.protected.lock().unwrap().insert(code.clone());
                    fields = Some(BTreeMap::from([(g.code.clone().context("verification field")?, code)]));
                    g.verification.clone().context("verification endpoint")?
                }
            }
            Step::Submit { url, fields: values } => {
                ensure!(scope.grant.post.contains(&url), "unapproved endpoint");
                fields = Some(values);
                url
            }
            Step::Upload { url, name, field } => {
                ensure!(scope.grant.post.contains(&url), "unapproved upload endpoint");
                upload = Some(UploadPart { name, field, base64: action.data.context("missing upload")? });
                url
            }
            Step::Download { url, .. } => {
                download = true;
                url
            }
            _ => bail!("not a transfer"),
        };
        scope.check(&url)?;
        let dest = Url::parse(&url)?;
        ensure!(
            download || (scope.grant.interact && dest.origin() == scope.base.origin()),
            "POST requires primary origin"
        );
        let page = scope.fetch(&self.shared, &url, fields, upload).await?;
        ensure!((200..300).contains(&page.status), "browser transfer returned HTTP {}", page.status);
        if download {
            return Ok(json!(page.body));
        }
        if let Some(key) = challenge {
            let public = *key.public_key().as_bytes();
            *scope.transport.challenge.lock().await = Some((key, Instant::now()));
            return Ok(json!({"verification":public}));
        }
        Ok(json!({"status":page.status}))
    }
}
// Test overlay only. No special DNS mapping, no untrusted input in a filesystem path.
async fn fixture(req: &PageRequest) -> Result<PublicPage> {
    let mut cookies = vec![];
    let body = match req.url.as_str() {
        "https://assets.invalid/test.js" => b"document.querySelector('b').id='assets'".to_vec(),
        "https://other.invalid/" => b"<h2>Another page</h2>".to_vec(),
        "https://fixture.invalid/catalog/" => tokio::fs::read("/test/catalog.html").await?,
        "https://fixture.invalid/catalog/login" => {
            let f = req.form.as_ref().context("form")?;
            ensure!(
                f.get("user").is_some_and(|v| v == "fixture-user")
                    && f.get("password").is_some_and(|v| v == "fixture-password"),
                "bad login"
            );
            cookies.push("stage=fixture-challenge; Secure; HttpOnly; Path=/".into());
            vec![]
        }
        "https://fixture.invalid/catalog/verify" => {
            ensure!(
                req.cookie.as_deref() == Some("stage=fixture-challenge")
                    && req.form.as_ref().and_then(|f| f.get("code")).is_some_and(|v| v == "654321"),
                "bad verification"
            );
            cookies.push("stage=fixture-session; Secure; HttpOnly; Path=/".into());
            vec![]
        }
        "https://fixture.invalid/catalog/account" => {
            ensure!(req.cookie.as_deref() == Some("stage=fixture-session"), "no session");
            b"<h1>Orders</h1>".to_vec()
        }
        "https://fixture.invalid/catalog/upload" => {
            ensure!(
                req.upload.as_ref().is_some_and(|u| u.field == "document" && u.base64 == "b3JpZ2luYWw="),
                "wrong upload"
            );
            vec![]
        }
        "https://fixture.invalid/catalog/submit" => {
            ensure!(req.form.as_ref().is_some_and(|f| f.contains_key("color")), "missing field");
            vec![]
        }
        "https://fixture.invalid/catalog/file" => b"downloaded".to_vec(),
        _ => bail!("unknown fixture"),
    };
    Ok(PublicPage {
        status: 200,
        content_type: if req.url.ends_with(".js") { "text/javascript" } else { "text/html; charset=utf-8" }
            .into(),
        body: STANDARD.encode(body),
        cookies,
    })
}
