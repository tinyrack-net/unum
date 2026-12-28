//! Synthetic loopback sites in a dedicated Chrome. Never point TEST_CDP at a real profile.
use super::*;
use axum::{
    Router,
    http::HeaderMap,
    response::{Html, Redirect},
    routing::get,
};
use futures::{SinkExt, StreamExt};
use std::sync::atomic::{AtomicUsize, Ordering};
use unum_proto::browser::Action;

struct Site {
    origin: String,
    other: String,
    /// Requests that reached the site outside the approved origins.
    escaped: Arc<AtomicUsize>,
    /// Selections whose handler tried to leave.
    picked: Arc<AtomicUsize>,
    servers: Vec<tokio::task::JoinHandle<()>>,
}
impl Drop for Site {
    fn drop(&mut self) {
        self.servers.iter().for_each(|s| s.abort());
    }
}

async fn serve(router: Router) -> (String, tokio::task::JoinHandle<()>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    (origin, tokio::spawn(async move { axum::serve(listener, router).await.unwrap() }))
}

async fn site() -> Site {
    let escaped = Arc::new(AtomicUsize::new(0));
    let hits = escaped.clone();
    let count = move || {
        hits.fetch_add(1, Ordering::SeqCst);
        async { Html("<title>outside</title><p>outside</p>") }
    };
    let (other, second) = serve(Router::new().route("/", get(count.clone()).post(count))).await;
    let target = other.clone();
    let links = format!(
        r#"<a href="{other}/">Direct</a><a href="/leave">Redirect</a>
        <form action="{other}/" method="post"><button>Post</button></form>
        <button onclick="location.href='{other}/'">Script</button>
        <select aria-label="Pick" onchange="location.href=this.value"><option>stay</option><option value="{other}/">go</option></select>
        <a href="/">Home</a>"#
    );
    let pick = format!(
        r#"<body><select autofocus onchange="fetch('/picked');location.href=this.value"><option value="/">stay</option><option value="{other}/">go</option></select><script>document.querySelector('select').focus()</script>"#
    );
    // A real choice: the handler stays, leaves or is redirected away.
    let choose = format!(
        r#"<body><p>inside</p><select aria-label="Pick" onchange="fetch('/picked');if(this.value!=='same')location.href=this.value"><option value="same">stay</option><option value="same">again</option><option value="{other}/">leave</option><option value="/leave">redirect</option></select>"#
    );
    // Leaves by itself while a refresh waits.
    let drift = format!(
        "<body><p>inside</p><script>setTimeout(()=>{{fetch('/picked');location.href=location.search==='?redirect'?'/leave':'{other}/'}},2500)</script>"
    );
    let picked = Arc::new(AtomicUsize::new(0));
    let fired = picked.clone();
    let show = "<script>document.querySelector('p').append(' cookie='+document.cookie+' local='+(localStorage.user??'none')+' session='+(sessionStorage.tab??'none')+'.')</script>";
    let router = Router::new()
        .route("/", get(move |headers: HeaderMap| async move {
            let sent = headers.get("cookie").is_some_and(|c| c.to_str().unwrap().contains("sid=ok"));
            Html(format!("<body><p>server={sent}</p>{show}"))
        }))
        .route("/enter", get(|| async {
            Html("<body>in<script>document.cookie='sid=ok;path=/';localStorage.user='me';sessionStorage.tab='here'</script>")
        }))
        .route("/late", get(|| async {
            Html("<body>in<script>setTimeout(()=>{document.cookie='sid=ok;path=/';localStorage.user='me';sessionStorage.tab='here'},1500)</script>")
        }))
        .route("/alert", get(|| async { Html("<script>alert('private test message')</script>") }))
        .route("/confirm", get(|| async { Html("<script>confirm('private test message')</script>") }))
        .route("/pick", get(move || async move { Html(pick) }))
        .route("/choose", get(move || async move { Html(choose) }))
        .route("/drift", get(move || async move { Html(drift) }))
        .route("/picked", get(move || { fired.fetch_add(1, Ordering::SeqCst); async { "ok" } }))
        .route("/set", get(|| async {
            Html("<body>set<script>const v=location.search.slice(1);document.cookie=v+'=1;path=/';localStorage.user=v</script>")
        }))
        .route("/refreshing", get(|| async {
            Html("<body>x<script>setTimeout(()=>{document.cookie='seen=1;path=/';localStorage.other='x'},5000)</script>")
        }))
        .route("/leave", get(move || async move { Redirect::to(&target) }))
        .route("/links", get(move || async move { Html(format!("<body>{links}")) }));
    let (origin, first) = serve(router).await;
    Site { origin, other, escaped, picked, servers: vec![first, second] }
}

async fn app() -> Result<TestApp> {
    TestApp::on_disk(Some(std::env::var("TEST_CDP")?)).await
}

const CALLS: [&str; 5] =
    ["browser_open", "browser_click", "browser_press", "browser_snapshot", "browser_close"];

async fn capsule(app: &UserScope, id: &str, site: &Site, body: &str) -> Result<()> {
    calling(app, id, site, body, &CALLS).await
}

async fn calling(app: &UserScope, id: &str, site: &Site, body: &str, calls: &[&str]) -> Result<()> {
    let profile = first_profile(app).await;
    let refresh = json!({"tool":"collect","browser":{"profile":profile,"origins":[site.origin]}});
    // Every browser call names the approved profile unless a case says otherwise.
    let body = format!(
        "const A={},B={},raw=tools;tools={{call:(n,a)=>raw.call(n,{{profile:'{profile}',...a}})}};{body}",
        json!(site.origin),
        json!(site.other)
    );
    granted(app, id, &body, json!(calls), refresh).await
}

const READ: &str = "const p=await tools.call('browser_open',{url:A+'/'});await storage.set('n',p);";

/// What a forced refresh sees on the signed-in page.
async fn seen(app: &Arc<UserScope>) -> Result<String> {
    let before = app.browsers.open_tabs();
    start(app, "read", 2, true).await?;
    let done = finished(app, "read", 2).await;
    assert_eq!(done.state, RefreshState::Succeeded, "{done:?}");
    assert_eq!(app.browsers.open_tabs(), before);
    let page = app.runtime.snapshot("read").await?.storage["n"].as_str().unwrap().to_owned();
    Ok(page[page.find("server=").unwrap()..].split_whitespace().collect::<Vec<_>>().join(" "))
}

const SIGNED_IN: &str = "server=true cookie=sid=ok local=me session=none.";
const SIGNED_OUT: &str = "server=false cookie= local=none session=none.";

#[tokio::test]
#[ignore = "requires dedicated Chrome TEST_CDP"]
async fn chromium_never_leaves_the_approved_sites_and_always_closes_tabs() -> Result<()> {
    let test = app().await?;
    let app = &test.app;
    let site = site().await;
    let work = add_profile(app, "work").await;
    let click = |name: &str| {
        format!(
            "const p=await tools.call('browser_open',{{url:A+'/links'}});\
             const ref=Number(p.match(/\\[(\\d+)\\] \\w+ \"{name}\"/)[1]);\
             await tools.call('browser_click',{{ref}});await tools.call('browser_snapshot',{{}});"
        )
    };
    let cases = [
        ("open", "await tools.call('browser_open',{url:B+'/'})".to_owned(), true),
        ("redirect", "await tools.call('browser_open',{url:A+'/leave'})".into(), false),
        ("direct", click("Direct"), true),
        ("hop", click("Redirect"), false),
        ("post", click("Post"), true),
        ("script", click("Script"), false),
        (
            "select",
            "await tools.call('browser_open',{url:A+'/pick'});await tools.call('browser_press',{key:'ArrowDown'});await tools.call('browser_snapshot',{})".into(),
            false,
        ),
        ("profile", format!("await tools.call('browser_open',{{url:A+'/',profile:'{work}'}})"), true),
    ];
    for (id, body, explained) in cases {
        capsule(app, id, &site, &format!("{body};await storage.set('n',1)")).await?;
        start(app, id, 2, false).await?;
        let done = finished(app, id, 2).await;
        eprintln!("{id}: {:?} {:?}", done.state, done.message);
        assert_eq!(site.escaped.load(Ordering::SeqCst), 0, "{id}");
        assert_eq!(app.browsers.open_tabs(), 0, "{id}");
        assert_eq!(done.state, RefreshState::Failed, "{id}");
        if explained {
            assert!(done.message.unwrap().contains("outside the sites approved"), "{id}");
        }
    }
    assert_eq!(site.picked.load(Ordering::SeqCst), 1);
    // Inside the approved site it may click and read without a prompt, under Allow.
    app.store.set_policy(Policy { mode: Mode::Auto, ..Default::default() }).await?;
    capsule(app, "home", &site, &format!("{}await storage.set('n',1)", click("Home"))).await?;
    start(app, "home", 2, false).await?;
    assert_eq!(finished(app, "home", 2).await.state, RefreshState::Succeeded);
    // An explicit Ask on the click still stops it.
    let mut policy = app.store.policy().await?;
    policy.rules.insert("browser_click".into(), Decision::Ask);
    app.store.set_policy(policy).await?;
    start(app, "home", 2, true).await?;
    assert_eq!(finished(app, "home", 2).await.state, RefreshState::NeedsAttention);
    assert_eq!(app.browsers.open_tabs(), 0);
    // Cancelled with a page open.
    capsule(app, "hang", &site, &format!("{READ}{SLOW}")).await?;
    start(app, "hang", 2, false).await?;
    while app.browsers.open_tabs() == 0 {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let begun = std::time::Instant::now();
    cancel(app, "hang", 2).await?;
    eprintln!("cancelled in {:?}", begun.elapsed());
    assert_eq!(status(app, "hang", 2).await?.state, RefreshState::Cancelled);
    assert_eq!(app.browsers.open_tabs(), 0);
    Ok(())
}

/// Opens /choose and picks one option of its native select.
fn pick(option: &str) -> String {
    format!(
        "const p=await tools.call('browser_open',{{url:A+'/choose'}});\
         const ref=Number(p.match(/\\[(\\d+)\\] combobox \"Pick\"/)[1]);\
         await storage.set('n',await tools.call('browser_select',{{ref,value:'{option}'}}));"
    )
}

#[tokio::test]
#[ignore = "requires dedicated Chrome TEST_CDP"]
async fn chromium_selecting_and_waiting_never_return_an_unapproved_page() -> Result<()> {
    let test = app().await?;
    let app = &test.app;
    let site = site().await;
    // The capsule keeps everything it is given, errors included, and reads again.
    let keep = |setup: &str, step: &str| {
        format!(
            "const got=[];const p=await tools.call('browser_open',{{url:A+'{setup}'}});\
             const ref=Number((p.match(/\\[(\\d+)\\] combobox/)??[])[1]);\
             for(const [name,args] of [{step},['browser_wait',{{text:'outside',timeout_ms:500}}],['browser_snapshot',{{}}]])\
             try{{got.push(await tools.call(name,args))}}catch(e){{got.push('refused '+e)}}\
             await storage.set('n',got);"
        )
    };
    let calls = ["browser_open", "browser_select", "browser_wait", "browser_snapshot"];
    for (id, setup, step) in [
        ("leave", "/choose", "['browser_select',{ref,value:'leave'}]"),
        ("redirect", "/choose", "['browser_select',{ref,value:'redirect'}]"),
        ("drift", "/drift", "['browser_wait',{text:'outside',timeout_ms:8000}]"),
        ("hop", "/drift?redirect", "['browser_wait',{text:'outside',timeout_ms:8000}]"),
        ("gone", "/drift", "['browser_wait',{gone:'inside',timeout_ms:8000}]"),
    ] {
        calling(app, id, &site, &keep(setup, step), &calls).await?;
        start(app, id, 2, false).await?;
        let done = finished(app, id, 2).await;
        let kept = app.runtime.snapshot(id).await?.storage.get("n").cloned().unwrap_or_default();
        eprintln!("{id}: {:?} {:?} {kept}", done.state, done.message);
        assert_eq!(site.escaped.load(Ordering::SeqCst), 0, "{id}");
        assert_eq!(app.browsers.open_tabs(), 0, "{id}");
        // Catching the error does not help: it ends the run and nothing is stored.
        assert_eq!((done.state, kept), (RefreshState::Failed, Value::Null), "{id}");
    }
    // Every page really tried to leave, so none of these failed earlier.
    assert_eq!(site.picked.load(Ordering::SeqCst), 5);
    Ok(())
}

#[tokio::test]
#[ignore = "requires dedicated Chrome TEST_CDP"]
async fn chromium_selecting_and_waiting_inherit_click_and_snapshot_rules() -> Result<()> {
    let test = app().await?;
    let app = &test.app;
    let site = site().await;
    let wait = "const p=await tools.call('browser_open',{url:A+'/choose'});\
                await storage.set('n',await tools.call('browser_wait',{text:'inside'}));";
    calling(app, "pick", &site, &pick("again"), &["browser_open", "browser_select"]).await?;
    calling(app, "wait", &site, wait, &["browser_open", "browser_wait"]).await?;
    let run = async |id: &str, rules: &[(&str, Decision)]| {
        let mut policy = app.store.policy().await.unwrap();
        policy.mode = Mode::Auto;
        policy.rules = rules.iter().map(|(k, d)| (k.to_string(), *d)).collect();
        app.store.set_policy(policy).await.unwrap();
        start(app, id, 2, true).await.unwrap();
        let done = finished(app, id, 2).await;
        assert_eq!(app.browsers.open_tabs(), 0, "{id} {rules:?}");
        done
    };
    for (id, base, own) in
        [("pick", "browser_click", "browser_select"), ("wait", "browser_snapshot", "browser_wait")]
    {
        for name in [base, own] {
            let ask = run(id, &[(name, Decision::Ask)]).await;
            assert_eq!((ask.state, ask.generation), (RefreshState::NeedsAttention, 0), "{id} {name}");
            let deny = run(id, &[(name, Decision::Deny)]).await;
            assert_eq!((deny.state, deny.generation), (RefreshState::Failed, 0), "{id} {name}");
            assert!(deny.message.unwrap().contains("blocked by your permissions"), "{id} {name}");
        }
        assert_eq!(site.picked.load(Ordering::SeqCst), 0, "{id}");
    }
    // The grant alone replaces the mode's default prompts.
    assert_eq!(run("pick", &[]).await.state, RefreshState::Succeeded);
    assert_eq!(run("wait", &[]).await.state, RefreshState::Succeeded);
    assert_eq!(site.picked.load(Ordering::SeqCst), 1);
    Ok(())
}

#[tokio::test]
#[ignore = "requires dedicated Chrome TEST_CDP"]
async fn chromium_background_runs_see_saved_sign_ins() -> Result<()> {
    let test = app().await?;
    let app = &test.app;
    let site = site().await;
    let profile = first_profile(app).await;
    capsule(app, "read", &site, READ).await?;
    assert_eq!(seen(app).await?, SIGNED_OUT);
    let go = |path: &str| Action::Navigate { url: format!("{}{path}", site.origin) };
    let later = Duration::from_millis(2500);
    // Agent actions save after each step. This page signs in later, as an owner
    // typing into the browser page does: only closing the tab saves that.
    let tab = app.browsers.direct_tab(profile).await?;
    tab.act(go("/late")).await?;
    tokio::time::sleep(later).await;
    // Still open and in use: neither waited for nor visible.
    assert_eq!(seen(app).await?, SIGNED_OUT);
    drop(tab);
    assert!(app.browsers.saving(profile));
    assert_eq!(seen(app).await?, SIGNED_IN);
    app.browsers.reset().await?;
    assert_eq!(seen(app).await?, SIGNED_OUT);
    // Signed in from a chat: visible at once, even with its tab still open.
    let conv = app.conversations.draft(None);
    let deps = crate::api::turn_deps(app, &conv, LlmClient::unconfigured(), None).await?;
    let open = json!({"profile":profile,"url":format!("{}/enter", site.origin)});
    crate::browser::call(&deps.turn(&conv), "browser_open", &open).await?;
    assert_eq!(seen(app).await?, SIGNED_IN);
    app.browsers.close(conv.id).await;
    app.browsers.reset().await?;
    // Cookies the site renews during a refresh are kept, over several saves.
    let renew = "await tools.call('browser_open',{url:A+'/enter'});await tools.call('browser_open',{url:A+'/set?renewed'});";
    capsule(app, "renew", &site, renew).await?;
    start(app, "renew", 2, true).await?;
    assert_eq!(finished(app, "renew", 2).await.state, RefreshState::Succeeded);
    let renewed = seen(app).await?;
    assert!(renewed.contains("sid=ok") && renewed.contains("renewed=1"), "{renewed}");
    app.browsers.reset().await?;
    // The refresh's page changes its cookies after the owner signed in elsewhere.
    // Its final save must not replace the newer sign-in.
    let wait = "await storage.set('n',0);const t=Date.now()+9000;while(Date.now()<t){}";
    let change = "await tools.call('browser_open',{url:A+'/refreshing'});";
    capsule(app, "slow", &site, &format!("{change}{wait}")).await?;
    start(app, "slow", 2, true).await?;
    while app.browsers.open_tabs() == 0 {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    tokio::time::sleep(Duration::from_secs(2)).await;
    let tab = app.browsers.direct_tab(profile).await?;
    tab.act(go("/enter")).await?;
    drop(tab);
    assert_eq!(finished(app, "slow", 2).await.state, RefreshState::Succeeded);
    assert_eq!(seen(app).await?, SIGNED_IN);
    app.browsers.reset().await?;
    // Two interactive sessions that both opened the site: the last save replaces
    // the other's for the whole site. Documented, and unchanged here.
    let (first, second) = (app.browsers.direct_tab(profile).await?, app.browsers.direct_tab(profile).await?);
    first.act(go("/")).await?;
    second.act(go("/")).await?;
    first.act(go("/set?first")).await?;
    second.act(go("/set?second")).await?;
    drop((first, second));
    let last = seen(app).await?;
    eprintln!("two sessions: {last}");
    assert!(last.contains("local=second") && !last.contains("first"), "{last}");
    Ok(())
}

#[tokio::test]
#[ignore = "requires dedicated Chrome TEST_CDP"]
async fn chromium_sign_in_socket_follows_the_grant() -> Result<()> {
    use tokio_tungstenite::{connect_async, tungstenite::Message};
    let test = app().await?;
    let app = &test.app;
    let site = site().await;
    let profile = first_profile(app).await;
    capsule(app, "read", &site, READ).await?;
    let (_, token) = test.root.store.create_session("test", None).await?;
    let (origin, server) = serve(crate::api::router(test.root.clone())).await;
    let connect = async |revision: i64| {
        let host = origin.strip_prefix("http://").unwrap();
        let url =
            format!("ws://{host}/ws/direct-browser/{profile}?token={token}&capsule=read&revision={revision}");
        let (mut socket, _) = connect_async(url).await.unwrap();
        // The viewer key: the tab is open.
        let first = socket.next().await;
        assert!(matches!(&first, Some(Ok(Message::Binary(key))) if key.len() == 32), "{revision}: {first:?}");
        socket
    };
    // Once the viewer sees the close, the slow save is registered and awaited.
    let mut socket = connect(2).await;
    socket.send(Message::Close(None)).await?;
    while let Some(Ok(message)) = socket.next().await {
        if message.is_close() {
            break;
        }
    }
    assert!(app.browsers.saving(profile));
    assert_eq!(seen(app).await?, SIGNED_OUT);
    assert!(!app.browsers.saving(profile));
    let closed = async |mut socket: tokio_tungstenite::WebSocketStream<_>| {
        let end = async {
            while let Some(Ok(m)) = socket.next().await {
                if m.is_close() {
                    break;
                }
            }
        };
        tokio::time::timeout(Duration::from_secs(5), end).await.expect("socket stays open");
    };
    let socket = connect(2).await;
    app.runtime.set_pod_permission("read", permission(2, Some(false)), &Policy::default()).await?;
    closed(socket).await;
    app.runtime.set_pod_permission("read", permission(3, Some(true)), &Policy::default()).await?;
    let socket = connect(4).await;
    let rename = PodManage::Rename { revision: 4, generation: 1, title: "New".into() };
    app.runtime.manage_pod("read", rename, false).await?;
    closed(socket).await;
    let socket = connect(5).await;
    app.disable();
    closed(socket).await;
    server.abort();
    Ok(())
}

#[tokio::test]
#[ignore = "requires dedicated Chrome TEST_CDP"]
async fn chromium_dialog_prevents_even_nested_refresh_writes() -> Result<()> {
    let test = app().await?;
    let app = &test.app;
    let site = site().await;
    app.runtime.put_pod(source("inner", files(COUNT, json!([]), NO_BROWSER)), false).await?;
    for name in ["alert", "confirm"] {
        let profile = first_profile(app).await;
        let refresh = json!({"tool":"collect","browser":{"profile":profile,"origins":[site.origin]}});
        let script = format!(
            "await tools.call('capsule__inner__collect',{{}});await storage.set('n',1);\
             await tools.call('browser_open',{{profile:'{profile}',url:'{}/{name}'}});",
            site.origin
        );
        granted(app, name, &script, json!(["capsule__inner__collect", "browser_open"]), refresh).await?;
        start(app, name, 2, true).await?;
        let result = finished(app, name, 2).await;
        assert_eq!(result.state, RefreshState::NeedsAttention, "{result:?}");
        assert!(!result.message.unwrap().contains("private test message"));
        assert_eq!(result.generation, 0);
        assert_eq!(app.runtime.refresh_generation("inner").await?, 0);
        assert_eq!(app.browsers.open_tabs(), 0);
    }
    Ok(())
}
