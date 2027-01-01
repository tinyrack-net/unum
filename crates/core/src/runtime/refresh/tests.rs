use super::*;
use crate::{policy::Policy, test_app::TestApp};
use unum_proto::pods::{PodInput, PodManage, PodPermission, PodRequest};

mod browser;

const NO_BROWSER: Value = Value::Null;

fn files(body: &str, calls: Value, refresh: Value) -> pods::Files {
    let mut manifest = json!({"tools":{"collect":{
        "description":"Collect","entry":"collect.js","calls":calls,
        "inputSchema":{"type":"object","properties":{"n":{"type":"number"}},"additionalProperties":false}
    }}});
    if refresh.get("browser").is_some() {
        manifest["permissions"] = json!({"profiles":["work"]});
    }
    if !refresh.is_null() {
        manifest["refresh"] = refresh;
    }
    let server = "export default {async fetch(r,e){\
        if(r.method==='POST')await e.storage.set('n',Number(await r.text()));\
        return Response.json(await e.storage.get('n')??null)}}";
    pods::Files::from([
        ("capsule.json".into(), manifest.to_string()),
        ("collect.js".into(), format!("export default async (args,{{storage,tools}})=>{{{body}}}")),
        ("server.js".into(), server.into()),
        ("public/app.html".into(), "<main></main>".into()),
        ("public/app.js".into(), String::new()),
        ("public/app.css".into(), String::new()),
    ])
}

fn source(id: &str, files: pods::Files) -> PodSource {
    PodSource {
        id: id.into(),
        title: "Demo".into(),
        description: None,
        icon: None,
        color: None,
        revision: 0,
        code: String::new(),
        files,
    }
}

fn permission(revision: i64, refresh: Option<bool>) -> PodPermission {
    PodPermission { revision, internet: false, browser: Some(true), personal_data: false, refresh }
}

async fn summary(r: &Resources, id: &str) -> PodSummary {
    r.pods().await.unwrap().into_iter().find(|p| p.id == id).unwrap()
}

/// Saves and grants. The capsule is at revision 2.
async fn granted(app: &UserScope, id: &str, body: &str, calls: Value, refresh: Value) -> Result<()> {
    let mut refresh = refresh;
    let profile = refresh.pointer("/browser/profile").and_then(Value::as_str).map(str::to_owned);
    if profile.is_some() {
        refresh["browser"]["profile"] = json!("work");
    }
    app.runtime.put_pod(source(id, files(body, calls, refresh)), false).await?;
    allow(app, id, profile).await?;
    app.runtime.set_pod_permission(id, permission(1, Some(true)), &Policy::default()).await
}

async fn allow(app: &UserScope, id: &str, profile: Option<String>) -> Result<()> {
    let mut a = super::super::access::load(app, id).await?;
    for decision in a.tools.values_mut().chain(a.network.values_mut()) {
        *decision = "allow".into();
    }
    if let Some(profile) = profile {
        a.profiles.insert("work".into(), Some(profile));
    }
    super::super::access::save(app, id, a).await?;
    Ok(())
}

async fn finished(app: &UserScope, id: &str, revision: i64) -> RefreshStatus {
    for _ in 0..1500 {
        let s = status(app, id, revision).await.unwrap();
        if s.state != RefreshState::Running {
            return s;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    panic!("refresh did not finish");
}

async fn idle(app: &UserScope, id: &str) {
    for _ in 0..500 {
        if app.runtime.refreshes.get(&(app.owner, id.into())).is_none() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    panic!("refresh still running");
}

const COUNT: &str = "await storage.set('n',(await storage.get('n')??0)+1);";
/// Blocks inside the worker, which only the parent can end.
const SLOW: &str = "const t=Date.now()+20000;while(Date.now()<t){}";

/// The profile every new account starts with.
async fn first_profile(app: &UserScope) -> Uuid {
    app.browsers.profile_settings(&app.vault).await.unwrap()[0].id
}

async fn add_profile(app: &UserScope, name: &str) -> Uuid {
    let new = unum_proto::browser::NewProfile { name: name.into(), description: String::new() };
    app.browsers.add_profile(new).await.unwrap().id
}

fn minimal() -> Value {
    json!({"tool":"collect"})
}

#[test]
fn declarations_are_strict() {
    let check = |calls: Value, refresh: Value| declaration(&files("", calls, refresh));
    let browser = |origins: Value| json!({"tool":"collect","browser":{"profile":"work","origins":origins}});
    assert!(check(json!([]), Value::Null).unwrap().is_none());
    let d = check(json!([]), minimal()).unwrap().unwrap();
    assert_eq!((d.min_interval_seconds, d.args), (60, json!({})));
    let ok =
        check(json!(["browser_open"]), browser(json!(["https://www.example.com", "https://a.test:444"])));
    assert_eq!(ok.unwrap().unwrap().browser.unwrap().profile, "work");
    assert!(
        check(json!([]), browser(json!((0..9).map(|i| format!("https://a{i}.test")).collect::<Vec<_>>())))
            .is_ok()
    );
    for (calls, refresh) in [
        (json!([]), json!({"tool":"missing"})),
        (json!([]), json!({"tool":"collect","args":{"n":"x"}})),
        (json!([]), json!({"tool":"collect","args":{"other":1}})),
        (json!([]), json!({"tool":"collect","minIntervalSeconds":86401})),
        (json!([]), json!({"tool":"collect","minIntervalSeconds":-1})),
        (json!([]), json!({"tool":"collect","interval":1})),
        (json!([]), json!("collect")),
        (json!(["browser_open"]), minimal()),
        (json!(["browser_fill_secret"]), browser(json!(["https://www.example.com"]))),
        (json!(["browser_dialog"]), browser(json!(["https://www.example.com"]))),
        (json!(["browser_request_help"]), browser(json!(["https://www.example.com"]))),
        (json!(["browser_enter_code"]), browser(json!(["https://www.example.com"]))),
        (json!(["browser_upload"]), browser(json!(["https://www.example.com"]))),
        (json!(["browser_download"]), browser(json!(["https://www.example.com"]))),
        (json!(["request_credential"]), minimal()),
        (json!([]), browser(json!([]))),
        (json!([]), browser(json!(["https://a.test", "https://a.test"]))),
        // As in tool arguments: the ID is required and a name is never one.
        (json!([]), json!({"tool":"collect","browser":{"origins":["https://a.test"]}})),
        (json!([]), json!({"tool":"collect","browser":{"profile":"Browser","origins":["https://a.test"]}})),
    ] {
        assert!(check(calls.clone(), refresh.clone()).is_err(), "{calls} {refresh}");
    }
    for origin in [
        "http://www.example.com",
        "https://www.example.com/",
        "https://www.example.com/path",
        "https://*.example.com",
        "https://user@www.example.com",
        "https://WWW.example.com",
        "https://www.example.com:443",
        "www.example.com",
        "",
    ] {
        assert!(check(json!([]), browser(json!([origin]))).is_err(), "{origin}");
    }
}

#[tokio::test]
async fn an_invalid_refresh_is_refused_on_save_but_never_hides_tools() -> Result<()> {
    let test = TestApp::new().await?;
    let r = &test.app.runtime;
    let bad = files("", json!([]), json!({"tool":"missing"}));
    assert!(r.put_pod(source("site", bad.clone()), false).await.is_err());
    r.manage("capsule_create", &json!({"capsule":"auto"})).await?;
    for path in ["collect.js", "capsule.json"] {
        r.manage("capsule_write", &json!({"capsule":"auto","path":path,"content":bad[path]})).await?;
    }
    assert_eq!(r.capsule_specs().await?[0].function.name, "capsule__auto__collect");
    let report = r.manage("capsule_validate", &json!({"capsule":"auto"})).await?;
    assert_eq!(report["ok"], false);
    assert_eq!(report["errors"].as_object().unwrap().keys().collect::<Vec<_>>(), ["capsule.json refresh"]);
    // A nested capsule may not bring browser access its caller did not declare.
    let nested = json!({"tools":{"open":{"description":"o","entry":"o.js","inputSchema":{"type":"object"},"calls":["browser_open"]}}});
    r.manage("capsule_create", &json!({"capsule":"nav"})).await?;
    for (path, content) in [("capsule.json", nested.to_string()), ("o.js", "export default ()=>1".into())] {
        r.manage("capsule_write", &json!({"capsule":"nav","path":path,"content":content})).await?;
    }
    let mut save = json!(source("outer", files("", json!(["capsule__nav__open"]), minimal())));
    assert!(r.prepare_save(&save).await.is_err());
    let scoped = |id: Uuid| json!({"tool":"collect","browser":{"profile":id,"origins":["https://a.test"]}});
    save["files"] = json!(files("", json!(["capsule__nav__open"]), scoped(Uuid::new_v4())));
    let unknown = r.prepare_save(&save).await.err().unwrap();
    assert!(format!("{unknown:#}").contains("declared profile alias"), "{unknown:#}");
    let scoped = json!({"tool":"collect","browser":{"profile":"work","origins":["https://a.test"]}});
    save["files"] = json!(files("", json!(["capsule__nav__open"]), scoped));
    r.prepare_save(&save).await?;
    Ok(())
}

#[tokio::test]
async fn refresh_inherits_capabilities_and_pins_the_current_source() -> Result<()> {
    let test = TestApp::new().await?;
    let (app, r) = (&test.app, &test.app.runtime);
    r.manage("capsule_create", &json!({"capsule":"lib"})).await?;
    let lib = json!({"tools":{"get":{"description":"g","entry":"g.js","inputSchema":{"type":"object"},"calls":["time_now"],"fetch":[{"url":"https://api.example.com/","methods":["GET"]}]}}});
    let write = |path: &str, content: String| json!({"capsule":"lib","path":path,"content":content});
    r.manage("capsule_write", &write("capsule.json", lib.to_string())).await?;
    r.manage("capsule_write", &write("g.js", "export default ()=>1".into())).await?;
    let profile = first_profile(app).await;
    let refresh = json!({"tool":"collect","minIntervalSeconds":5,"browser":{"profile":"work","origins":["https://a.test"]}});
    let src = source("site", files("", json!(["capsule__lib__get", "browser_open"]), refresh));
    assert!(!r.put_pod(src, false).await?.refresh);
    allow(app, "site", Some(profile.to_string())).await?;
    let card = summary(r, "site").await;
    let request = card.refresh_request.unwrap();
    assert!(card.refresh && card.internet && !card.personal_data);
    assert_eq!(request.calls, ["browser_open", "capsule__lib__get", "time_now"]);
    assert_eq!(request.fetch[0].url, "https://api.example.com/");
    assert_eq!((request.profile, request.profile_name.as_deref()), (Some(profile), Some("Browser")));
    let original = r.refresh_approval("site", 1).await?;
    let fault = unum_proto::runtime::RuntimeFault {
        code: "STORAGE_FULL".into(),
        limit: Some(262144),
        actual: None,
        unit: Some("bytes".into()),
    };
    let public = explain(&original, &fault.into());
    assert_eq!(public.message, Some("The capsule has reached its storage limit."));
    r.manage("capsule_write", &write("g.js", "export default ()=>2".into())).await?;
    assert_ne!(original.digest, r.refresh_approval("site", 1).await?.digest);
    {
        let key = "capsule:run:site";
        let mut policy = app.store.policy().await?;
        policy.rules = BTreeMap::from([(key.into(), Decision::Deny)]);
        app.store.set_policy(policy).await?;
        assert!(!summary(r, "site").await.refresh);
        assert!(start(app, "site", 1, false).await.unwrap_err().is::<NotGranted>());
    }
    let mut policy = app.store.policy().await?;
    policy.rules = BTreeMap::from([("fetch".into(), Decision::Deny)]);
    app.store.set_policy(policy).await?;
    assert!(summary(r, "site").await.refresh);
    assert!(r.put_pod(r.pod_source("site").await?, false).await?.refresh);
    assert!(r.refresh_approval("site", 1).await.is_err_and(|e| e.is::<Changed>()));
    Ok(())
}

#[tokio::test]
async fn runs_unlisted_without_a_model_and_respects_the_interval() -> Result<()> {
    // Point REFRESH_TEST_DB at an empty disposable PostgreSQL database to cover it too.
    let database = std::env::var("REFRESH_TEST_DB").unwrap_or(unum_test_db::fresh().await?);
    let test = TestApp::open(&database, None).await?;
    let app = &test.app;

    let body = format!(
        "await tools.call('time_now',{{}});if(await storage.get('n')===2)throw Error('page text secret');{COUNT}"
    );
    granted(app, "site", &body, json!(["time_now"]), minimal()).await?;
    let before = status(app, "site", 2).await?;
    assert_eq!((before.state, before.last_success_at), (RefreshState::Idle, None));
    let first = start(app, "site", 2, false).await?;
    assert_eq!((first.state, first.finished_at), (RefreshState::Running, None));
    let done = finished(app, "site", 2).await;
    assert_eq!(done.state, RefreshState::Succeeded, "{done:?}");
    assert_eq!((done.run.clone(), done.generation), (first.run, 1));
    assert_eq!(done.last_success_at, done.finished_at);
    assert!(matches!(app.conversations.list().await?.as_slice(), [main] if main.is_main));
    let saved: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM conversations WHERE is_main=0")
        .fetch_one(&app.store.db.pool)
        .await?;
    assert_eq!(saved, 0);
    // Within the interval the recent result is returned; force runs again.
    assert_eq!(start(app, "site", 2, false).await?.run, done.run);
    assert_ne!(start(app, "site", 2, true).await?.run, done.run);
    let second = finished(app, "site", 2).await;
    assert_eq!((second.state, second.generation), (RefreshState::Succeeded, 2));
    start(app, "site", 2, true).await?;
    let failed = finished(app, "site", 2).await;
    assert_eq!((failed.state, failed.generation), (RefreshState::Failed, 2));
    assert_eq!(failed.last_success_at, second.finished_at);
    assert!(!failed.message.unwrap().contains("secret"));
    // As after a restart: nothing in memory, the interval still holds.
    let fresh = Resources {
        deliveries: Default::default(),
        control: app.runtime.control.clone(),
        store: app.runtime.store.clone(),
        db: app.runtime.db.clone(),
        refreshes: Default::default(),
        profiles: app.runtime.profiles.clone(),
    };
    let last = fresh.refresh_finished("site").await?.unwrap();
    assert_eq!((last.status.run, last.status.last_success_at), (failed.run.clone(), second.finished_at));
    assert_eq!(start(app, "site", 2, false).await?.run, failed.run);
    sqlx::query("UPDATE capsule_refreshes SET finished_at=finished_at-60001")
        .execute(&app.store.db.pool)
        .await?;
    assert_ne!(start(app, "site", 2, false).await?.run, failed.run);
    finished(app, "site", 2).await;
    // A source edit forgets the result but not the last success. Deletion does.
    let r = &app.runtime;
    let mut changed = r.pod_source("site").await?;
    changed.files.insert("note.js".into(), "// new".into());
    r.put_pod(changed, false).await?;
    r.set_pod_permission("site", permission(3, Some(true)), &Policy::default()).await?;
    let edited = status(app, "site", 4).await?;
    assert_eq!((edited.state, edited.last_success_at), (RefreshState::Idle, second.finished_at));
    let generation = edited.generation;
    r.manage_pod("site", PodManage::Delete { revision: 4, generation }, false).await?;
    let rows: i64 =
        sqlx::query_scalar("SELECT COUNT(*) FROM capsule_refreshes").fetch_one(&r.db.pool).await?;
    assert_eq!(rows, 0);
    Ok(())
}

#[tokio::test]
async fn one_run_at_a_time_and_every_revocation_stops_it() -> Result<()> {
    let test = TestApp::new().await?;
    let app = &test.app;
    let r = &app.runtime;
    granted(app, "site", SLOW, json!([]), minimal()).await?;
    let (a, b) = tokio::join!(start(app, "site", 2, false), start(app, "site", 2, true));
    let (a, b) = (a?, b?);
    assert!(a.run.is_some() && a.run == b.run);
    assert_eq!(status(app, "site", 2).await?.state, RefreshState::Running);
    assert!(cancel(app, "site", 1).await.unwrap_err().is::<Changed>());
    cancel(app, "site", 2).await?;
    let stopped = status(app, "site", 2).await?;
    assert_eq!((stopped.state, stopped.generation), (RefreshState::Cancelled, 0));
    cancel(app, "site", 2).await?;
    let policy = Policy::default();
    // Turning the permission off.
    start(app, "site", 2, true).await?;
    r.set_pod_permission("site", permission(2, Some(false)), &policy).await?;
    idle(app, "site").await;
    // Editing the source. The next start does not join the old run.
    r.set_pod_permission("site", permission(3, Some(true)), &policy).await?;
    let old = start(app, "site", 4, true).await?;
    r.put_pod(r.pod_source("site").await?, false).await?;
    r.set_pod_permission("site", permission(5, Some(true)), &policy).await?;
    let new = start(app, "site", 6, true).await?;
    assert_ne!(old.run, new.run);
    // Suspending the account, even briefly.
    app.disable();
    app.enable();
    idle(app, "site").await;
    assert_eq!(status(app, "site", 6).await?.state, RefreshState::Cancelled);
    start(app, "site", 6, true).await?;
    r.manage_pod("site", PodManage::Delete { revision: 6, generation: 0 }, false).await?;
    idle(app, "site").await;
    assert!(status(app, "site", 6).await.unwrap_err().is::<Changed>());
    Ok(())
}

#[tokio::test]
async fn explicit_rules_and_capsule_access_win() -> Result<()> {
    let test = TestApp::new().await?;
    let app = &test.app;
    let body = format!("await tools.call('time_now',{{}});{COUNT}");
    granted(app, "site", &body, json!(["time_now"]), minimal()).await?;
    let mut blocked_default = app.store.policy().await?;
    blocked_default.mode = Mode::Deny;
    app.store.set_policy(blocked_default).await?;
    assert!(start(app, "site", 2, true).await.unwrap_err().is::<NotGranted>());
    let mut ask = app.store.policy().await?;
    ask.mode = Mode::Ask;
    app.store.set_policy(ask).await?;
    assert!(start(app, "site", 2, true).await.unwrap_err().is::<NotGranted>());
    let run = async |rules: &[(&str, Decision)]| {
        let mut policy = app.store.policy().await.unwrap();
        policy.mode = Mode::Auto;
        policy.rules = rules.iter().map(|(k, d)| (k.to_string(), *d)).collect();
        app.store.set_policy(policy).await.unwrap();
        start(app, "site", 2, true).await.unwrap();
        finished(app, "site", 2).await
    };
    for name in ["time_now", "runtime_run", "capsule__site__collect"] {
        let ask = run(&[(name, Decision::Ask)]).await;
        assert_eq!((ask.state, ask.generation), (RefreshState::NeedsAttention, 0), "{name}");
        let deny = run(&[(name, Decision::Deny)]).await;
        assert_eq!((deny.state, deny.generation), (RefreshState::Failed, 0), "{name}");
        assert!(deny.message.unwrap().contains("blocked by your permissions"), "{name}");
    }
    // Refresh consent is separate from tool policy.
    let approval = app.runtime.refresh_approval("site", 2).await?;
    let blocked = Policy { mode: Mode::Deny, ..Default::default() };
    assert_eq!(crate::policy::decide(&blocked, "runtime_run", None, false, &Value::Null), Decision::Deny);
    let mut policy = Policy { mode: Mode::Smart, ..Default::default() };
    crate::policy::restrict(
        &mut policy,
        &BTreeMap::from([("env_*".into(), Decision::Deny), ("time_now".into(), Decision::Ask)]),
    );
    policy.rules.insert("browser_click".into(), Decision::Ask);

    let decide = |name: &str| crate::policy::decide(&policy, name, None, false, &Value::Null);
    assert_eq!((decide("env_exec"), decide("time_now")), (Decision::Deny, Decision::Ask));
    assert_eq!(crate::policy::browser_consent(&policy, "browser_click"), Decision::Ask);
    assert_eq!(crate::policy::browser_consent(&policy, "browser_type"), Decision::Ask);
    for tool in
        ["browser_fill_secret", "browser_request_help", "browser_tabs", "browser_new_tool", "ask_user"]
    {
        assert!(approval.tool(tool).is_err(), "{tool}");
    }
    use crate::host_features::{BrowserUse, Requirement, refresh_callable, required};
    for (tool, class) in [
        ("browser_click", BrowserUse::Act),
        ("browser_select", BrowserUse::Act),
        ("browser_snapshot", BrowserUse::Read),
        ("browser_blockers", BrowserUse::Read),
        ("browser_wait", BrowserUse::Read),
    ] {
        assert_eq!(required(tool), Requirement::Page(class));
        approval.tool(tool)?;
    }
    // Every browser tool this build offers is either classified or known to need the owner.
    for spec in crate::browser::specs() {
        let name = spec.function.name.as_str();
        let owner = matches!(
            name,
            "browser_upload"
                | "browser_download"
                | "browser_tabs"
                | "browser_screenshot"
                | "browser_fill_secret"
                | "browser_enter_code"
                | "browser_request_help"
                | "browser_dialog"
        );
        assert_eq!(!refresh_callable(name), owner, "{name}");
    }
    // No owner interaction is available to approve a capsule's Ask.
    let mut access = super::super::access::load(app, "site").await?;
    access.tools.insert("time_now".into(), "ask".into());
    let mut access = super::super::access::save(app, "site", access).await?;
    assert_eq!(run(&[]).await.state, RefreshState::NeedsAttention);
    access.tools.insert("time_now".into(), "deny".into());
    let mut access = super::super::access::save(app, "site", access).await?;
    assert_eq!(run(&[]).await.state, RefreshState::Failed);
    access.tools.insert("time_now".into(), "allow".into());
    super::super::access::save(app, "site", access).await?;
    assert_eq!(run(&[]).await.state, RefreshState::Succeeded);
    Ok(())
}

#[tokio::test]
async fn login_required_only_links_to_approved_sites() -> Result<()> {
    let test = TestApp::new().await?;
    let app = &test.app;
    let profile = first_profile(app).await;
    let browser = json!({"tool":"collect","browser":{"profile":profile,"origins":["https://a.test"]}});
    for (i, (text, state, url)) in [
        ("LOGIN_REQUIRED", RefreshState::LoginRequired, None),
        ("LOGIN_REQUIRED https://a.test/in?x=1", RefreshState::LoginRequired, Some("https://a.test/in?x=1")),
        ("LOGIN_REQUIRED https://b.test/in", RefreshState::LoginRequired, None),
        ("LOGIN_REQUIRED https://u:p@a.test/", RefreshState::LoginRequired, None),
        ("LOGIN_REQUIRED javascript:1", RefreshState::LoginRequired, None),
        ("LOGIN_REQUIRED_SOON", RefreshState::Failed, None),
        ("not LOGIN_REQUIRED https://a.test/", RefreshState::Failed, None),
    ]
    .into_iter()
    .enumerate()
    {
        let id = format!("site{i}");
        granted(app, &id, &format!("throw Error({})", json!(text)), json!([]), browser.clone()).await?;
        start(app, &id, 2, false).await?;
        let done = finished(app, &id, 2).await;
        assert_eq!((done.state, done.login_url.as_deref()), (state, url), "{text}");
        assert!(!done.message.unwrap().contains("test/"));
    }
    Ok(())
}

fn request(method: &str, body: Option<&str>) -> PodRequest {
    PodRequest {
        method: method.into(),
        path: "/api/n".into(),
        body: body.map(Into::into),
        content_type: None,
    }
}

#[tokio::test]
async fn views_survive_a_refresh_and_their_writes_are_never_overwritten() -> Result<()> {
    use unum_proto::pods::PodHttpInput;
    let test = TestApp::new().await?;
    let app = &test.app;
    let r = &app.runtime;
    granted(app, "site", COUNT, json!([]), minimal()).await?;
    let call = |id: &'static str, generation, request| {
        r.pod_http(app, id, PodHttpInput { revision: 2, generation, request }, pods::Access::Browser)
    };
    start(app, "site", 2, true).await?;
    assert_eq!(finished(app, "site", 2).await.generation, 1);
    // A view opened at generation 0 reads on, and learns the new generation.
    let read = call("site", None, request("GET", None)).await?;
    assert_eq!((read.generation, read.response.body.as_str()), (1, "1"));
    let form = PodInput { revision: 2, generation: None, fields: Default::default() };
    assert_eq!(r.prepare_pod_generation("site", form).await?, 1);
    for (generation, req) in [
        (Some(0), request("GET", None)),
        (Some(0), request("POST", Some("7"))),
        (None, request("POST", Some("7"))),
    ] {
        assert!(call("site", generation, req).await.is_err());
    }
    // External resources still name the exact current generation.
    let external = || PodRequest { path: "https://127.0.0.1/".into(), ..request("GET", None) };
    r.set_pod_permission("site", PodPermission { internet: true, ..permission(2, None) }, &Policy::default())
        .await?;
    let fetch = |generation| {
        r.pod_http(
            app,
            "site",
            PodHttpInput { revision: 3, generation, request: external() },
            pods::Access::Browser,
        )
    };
    assert!(fetch(None).await.is_err());
    assert!(fetch(Some(0)).await.unwrap_err().is::<Changed>());
    assert!(fetch(Some(1)).await.unwrap_err().to_string().contains("network not permitted"));

    let slow = format!("const t=Date.now()+2500;while(Date.now()<t){{}}{COUNT}");
    granted(app, "busy", &slow, json!([]), minimal()).await?;
    start(app, "busy", 2, true).await?;
    // Let the refresh read its snapshot first.
    tokio::time::sleep(Duration::from_millis(700)).await;
    assert_eq!(call("busy", Some(0), request("POST", Some("7"))).await?.generation, 1);
    let lost = finished(app, "busy", 2).await;
    assert_eq!((lost.state, lost.generation), (RefreshState::Failed, 1), "{lost:?}");
    assert!(lost.message.unwrap().contains("data changed during the refresh"));
    assert_eq!(call("busy", None, request("GET", None)).await?.response.body, "7");
    Ok(())
}

#[tokio::test]
async fn waits_for_a_sign_in_that_is_still_being_saved() -> Result<()> {
    // The browser is unreachable: getting past the wait shows as another failure.
    let test =
        Box::pin(TestApp::open(&unum_test_db::fresh().await?, Some("http://127.0.0.1:9".into()))).await?;
    let app = &test.app;
    let (first, work) = (first_profile(app).await, add_profile(app, "Work").await);
    let refresh = json!({"tool":"collect","browser":{"profile":first,"origins":["https://a.test"]}});
    let body = "await tools.call('browser_open',{profile:'work',url:'https://a.test/'})";
    Box::pin(granted(app, "site", body, json!(["browser_open"]), refresh)).await?;
    let other = app.browsers.hold_close(work);
    for (saved, expected) in [(true, "The refresh failed."), (false, "could not be saved")] {
        let done = app.browsers.hold_close(first);
        Box::pin(start(app, "site", 2, true)).await?;
        tokio::time::sleep(Duration::from_millis(1500)).await;
        assert_eq!(status(app, "site", 2).await?.state, RefreshState::Running);
        done(saved);
        let result = finished(app, "site", 2).await;
        assert_eq!(result.state, RefreshState::Failed);
        assert!(result.message.as_deref().unwrap().contains(expected), "{result:?}");
    }
    // The wait itself can be cancelled.
    let done = app.browsers.hold_close(first);
    Box::pin(start(app, "site", 2, true)).await?;
    tokio::time::sleep(Duration::from_millis(500)).await;
    let begun = std::time::Instant::now();
    cancel(app, "site", 2).await?;
    assert!(begun.elapsed() < Duration::from_secs(5));
    assert_eq!(status(app, "site", 2).await?.state, RefreshState::Cancelled);
    done(true);
    other(true);
    Ok(())
}

#[tokio::test]
async fn http_contract() -> Result<()> {
    let test = TestApp::new().await?;
    let app = &test.app;
    app.runtime.put_pod(source("site", files(COUNT, json!([]), minimal())), false).await?;
    app.runtime.put_pod(source("plain", files(COUNT, json!([]), NO_BROWSER)), false).await?;
    let (_, token) = test.root.store.create_session("test", None).await?;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let address = listener.local_addr()?;
    let router = crate::api::router(test.root.clone());
    let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    let http = reqwest::Client::builder().no_proxy().build()?;
    let base = format!("http://{address}/api/capsules");
    let post = |id: &str, body: Value| http.post(format!("{base}/{id}/refresh")).json(&body);
    let site = format!("{base}/site/refresh?revision=");
    assert_eq!(post("site", json!({"revision":1,"force":false})).send().await?.status(), 401);
    let send = async |req: reqwest::RequestBuilder| req.bearer_auth(&token).send().await.unwrap();
    assert_eq!(send(post("plain", json!({"revision":1,"force":false}))).await.status(), 403);
    assert_eq!(send(post("site", json!({"revision":9}))).await.status(), 409);
    assert_eq!(send(post("absent", json!({"revision":1}))).await.status(), 409);
    let grant = http.put(format!("{base}/plain/permissions")).json(&json!({"revision":1,"refresh":true}));
    assert_eq!(send(grant).await.status(), 400);
    let grant = http.put(format!("{base}/site/permissions")).json(&json!({"revision":1,"refresh":true}));
    assert_eq!(send(grant).await.status(), 204);
    let library: Value = send(http.get(format!("{base}/-/library"))).await.json().await?;
    let row = |id: &str| library.as_array().unwrap().iter().find(|r| r["id"] == id).unwrap().clone();
    assert_eq!(row("site")["refresh"], true);
    assert_eq!(
        row("site")["refresh_request"],
        json!({"tool":"collect","calls":[],"fetch":[],"profile":null,"profile_name":null,"origins":[],"blockers":[],"min_interval_seconds":60})
    );
    assert_eq!((&row("plain")["refresh"], &row("plain")["refresh_request"]), (&json!(false), &Value::Null));
    let idle: Value = send(http.get(format!("{site}2"))).await.json().await?;
    assert_eq!(
        idle,
        json!({"state":"idle","run":null,"started_at":null,"finished_at":null,"last_success_at":null,
            "generation":0,"message":null,"login_url":null})
    );
    let started: Value = send(post("site", json!({"revision":2,"force":false}))).await.json().await?;
    assert_eq!(started["state"], "running");
    finished(app, "site", 2).await;
    let done: Value = send(http.get(format!("{site}2"))).await.json().await?;
    assert_eq!((&done["state"], &done["run"]), (&json!("succeeded"), &started["run"]));
    assert_eq!(send(http.delete(format!("{site}1"))).await.status(), 409);
    assert_eq!(send(http.delete(format!("{site}2"))).await.status(), 204);
    // Another account sees neither the capsule nor its runs.
    assert_eq!(send(http.get(format!("{site}1"))).await.status(), 409);

    // Direct browsing needs a profile owned by the signed-in account. Capsule sign-in also needs its grant.
    let direct = async |query: &str, profile: &str| {
        let url = format!("ws://{address}/ws/direct-browser/{profile}?token={token}{query}");
        match tokio_tungstenite::connect_async(url).await {
            Err(tokio_tungstenite::tungstenite::Error::Http(r)) => r.status().as_u16(),
            other => panic!("unexpected {other:?}"),
        }
    };
    let (first, work) = (first_profile(app).await, add_profile(app, "Work").await);
    let (id, work) = (first.to_string(), work.to_string());
    // A name does not address a profile.
    assert_eq!(direct("", "Browser").await, 400);
    assert_eq!(direct("", &id).await, 503);
    assert_eq!(direct("", &Uuid::new_v4().to_string()).await, 404);
    // Granted, but without browser access there is no approved profile.
    assert_eq!(direct("&capsule=site&revision=2", &id).await, 403);
    assert_eq!(direct("&capsule=site&revision=1", &id).await, 409);
    assert_eq!(direct("&capsule=site", &id).await, 400);
    let scoped = json!({"tool":"collect","browser":{"profile":first,"origins":["https://a.test"]}});
    granted(app, "web", "", json!([]), scoped).await?;
    assert_eq!(direct("&capsule=web&revision=2", &work).await, 403);
    // Accepted; this server has no browser.
    assert_eq!(direct("&capsule=web&revision=2", &id).await, 503);
    app.runtime.set_pod_permission("web", permission(2, Some(false)), &Policy::default()).await?;
    // Old clients can no longer use the refresh bit to override global Allow.
    assert_eq!(direct("&capsule=web&revision=3", &id).await, 503);
    // The routes that rename and delete a profile tell open refreshes about it.
    app.runtime.set_pod_permission("web", permission(3, Some(true)), &Policy::default()).await?;
    let profile = format!("http://{address}/api/browser/profiles/{first}");
    let labels = json!({"name":"Home","description":"","previous_name":"Browser","previous_description":""});
    assert_eq!(send(http.put(&profile).json(&labels)).await.status(), 204);
    let card = summary(&app.runtime, "web").await;
    assert_eq!((card.refresh, card.refresh_request.unwrap().profile_name.as_deref()), (true, Some("Home")));
    let revoked = app.runtime.refresh_revoked("web", 4);
    tokio::pin!(revoked);
    assert!(tokio::time::timeout(Duration::from_millis(100), &mut revoked).await.is_err());
    assert_eq!(send(http.delete(&profile)).await.status(), 204);
    tokio::time::timeout(Duration::from_secs(5), revoked).await?;
    assert_eq!(direct("&capsule=web&revision=4", &id).await, 403);
    server.abort();
    Ok(())
}

#[tokio::test]
async fn consent_follows_the_profile_id_not_its_name() -> Result<()> {
    let test = TestApp::new().await?;
    let (app, r) = (&test.app, &test.app.runtime);
    let policy = Policy::default();
    let work = add_profile(app, "Work").await;
    let scoped = |id: Uuid| json!({"tool":"collect","browser":{"profile":id,"origins":["https://a.test"]}});
    granted(app, "site", COUNT, json!([]), scoped(work)).await?;
    let digest = r.refresh_digest("site", 2).await?;
    let label = |old: &str, new: &str| unum_proto::browser::UpdateProfile {
        name: new.into(),
        description: String::new(),
        previous_name: old.into(),
        previous_description: String::new(),
    };
    // Renamed, even with its old name given to another profile: same consent.
    app.browsers.update_profile(work, &label("Work", "Company")).await?;
    let other = add_profile(app, "Work").await;
    let card = summary(r, "site").await;
    let request = card.refresh_request.unwrap();
    assert_eq!((card.refresh, request.profile), (true, Some(work)));
    assert_eq!(request.profile_name.as_deref(), Some("Company"));
    assert_eq!(r.refresh_digest("site", 2).await?, digest);
    let approval = r.refresh_approval("site", 2).await?;
    let url = reqwest::Url::parse("https://a.test/")?;
    approval.page(Some(work), &url)?;
    assert!(approval.uses_profile(work) && !approval.uses_profile(other));
    for wrong in [Some(other), None] {
        assert!(approval.page(wrong, &url).unwrap_err().is::<Blocked>());
    }
    start(app, "site", 2, true).await?;
    assert_eq!(finished(app, "site", 2).await.state, RefreshState::Succeeded);
    // Deleted and recreated with the same name: nothing is inherited.
    app.browsers.remove_profile(work).await?;
    let again = add_profile(app, "Company").await;
    assert_ne!(again, work);
    let card = summary(r, "site").await;
    let request = card.refresh_request.unwrap();
    assert_eq!((card.refresh, request.profile, request.profile_name), (false, Some(work), None));
    assert!(start(app, "site", 2, true).await.unwrap_err().is::<NotGranted>());
    assert!(r.refresh_approval("site", 2).await.is_err_and(|e| e.is::<NotGranted>()));
    // Nor can it be granted while the profile does not resolve.
    assert!(r.set_pod_permission("site", permission(2, Some(true)), &policy).await.is_err());
    assert_eq!(summary(r, "site").await.revision, 2);

    // A valid replacement inherits Allow but gets a new execution digest.
    let mut changed = r.pod_source("site").await?;
    let alias = json!({"tool":"collect","browser":{"profile":"work","origins":["https://a.test"]}});
    changed.files = files(COUNT, json!([]), alias.clone());
    assert!(!r.put_pod(changed, false).await?.refresh);
    allow(app, "site", Some(again.to_string())).await?;
    r.set_pod_permission("site", permission(3, Some(true)), &policy).await?;
    assert_ne!(r.refresh_digest("site", 4).await?, digest);
    // Another account's profile ID is as unknown as a deleted one.
    let theirs = app.browsers.scoped(Uuid::new_v4());
    let foreign = theirs.profile_settings(&app.vault).await?[0].id;
    let bad = r.put_pod(source("foreign", files(COUNT, json!([]), alias)), false).await?;
    assert_eq!(bad.refresh_request.unwrap().profile_name, None);
    assert!(allow(app, "foreign", Some(foreign.to_string())).await.is_err());
    assert!(r.set_pod_permission("foreign", permission(1, Some(true)), &policy).await.is_err());
    Ok(())
}

#[tokio::test]
async fn deleting_the_profile_stops_a_running_refresh() -> Result<()> {
    // Cancellation may replace a connection; keep the schema across reconnects.
    let test = TestApp::on_disk(None).await?;
    let (app, r) = (&test.app, &test.app.runtime);
    let work = add_profile(app, "Work").await;
    let refresh = json!({"tool":"collect","browser":{"profile":work,"origins":["https://a.test"]}});
    granted(app, "site", &format!("{SLOW}{COUNT}"), json!([]), refresh).await?;
    start(app, "site", 2, true).await?;
    app.browsers.remove_profile(work).await?;
    add_profile(app, "Work").await;
    r.changed();
    idle(app, "site").await;
    let last = r.refresh_finished("site").await?.unwrap().status;
    assert_eq!((last.state, last.generation), (RefreshState::Cancelled, 0));
    Ok(())
}

#[tokio::test]
async fn browser_refresh_stages_nested_writes_until_success() -> Result<()> {
    let test = TestApp::new().await?;
    let app = &test.app;
    let profile = first_profile(app).await;
    let refresh = json!({"tool":"collect","browser":{"profile":profile,"origins":["https://a.test"]}});
    app.runtime.put_pod(source("inner", files(COUNT, json!([]), NO_BROWSER)), false).await?;
    let calls = json!(["capsule__inner__collect"]);
    let body =
        "await tools.call('capsule__inner__collect',{});await tools.call('capsule__inner__collect',{});";
    granted(app, "fail", &format!("{body}throw Error('stop')"), calls.clone(), refresh.clone()).await?;
    start(app, "fail", 2, true).await?;
    assert_eq!(finished(app, "fail", 2).await.state, RefreshState::Failed);
    assert_eq!(app.runtime.refresh_generation("inner").await?, 0);
    granted(app, "pass", body, calls, refresh).await?;
    start(app, "pass", 2, true).await?;
    let done = finished(app, "pass", 2).await;
    assert_eq!(done.state, RefreshState::Succeeded, "{done:?}");
    assert_eq!(app.runtime.snapshot("inner").await?.storage["n"], 2);
    Ok(())
}

fn modal_rule() -> Value {
    json!({"type":"modal","message":"Report unavailable","button":"Close","action":"dismiss","onResolved":"report_error"})
}

#[test]
fn blocker_rules_are_exact_and_round_trip() -> Result<()> {
    let loading = json!({"type":"loading","action":"wait","timeoutMs":30000});
    let parse = |rules: Value| {
        let refresh = json!({"tool":"collect","browser":{"profile":"work","origins":["https://a.test"],"blockers":rules}});
        declaration(&files("", json!(["browser_blockers", "browser_wait"]), refresh))
    };
    let rules = json!([modal_rule(), loading]);
    let d = parse(rules.clone())?.unwrap();
    assert_eq!(serde_json::to_value(d.request(&[]))?["blockers"], rules);
    assert!(d.allows("browser_resolve"));
    assert!(!parse(json!([loading]))?.unwrap().allows("browser_resolve"));
    for invalid in [
        json!(null),
        json!({}),
        json!([modal_rule(), modal_rule()]),
        json!([loading, loading]),
        json!([{"type":"challenge","action":"dismiss"}]),
    ] {
        assert!(parse(invalid).is_err());
    }
    for (mut rule, key, value) in [
        (modal_rule(), "type", json!("dialog")),
        (modal_rule(), "message", json!(" ")),
        (modal_rule(), "button", json!("")),
        (modal_rule(), "action", json!("wait")),
        (modal_rule(), "onResolved", json!("continue")),
        (modal_rule(), "timeoutMs", json!(10)),
        (modal_rule(), "selector", json!("button")),
        (loading.clone(), "button", Value::Null),
        (loading.clone(), "action", json!("dismiss")),
        (loading.clone(), "timeoutMs", json!(0)),
        (loading.clone(), "timeoutMs", json!(30001)),
        (loading.clone(), "timeoutMs", json!(1.5)),
    ] {
        rule[key] = value;
        assert!(parse(json!([rule])).is_err(), "{rule}");
    }
    for mut rule in [modal_rule(), loading] {
        for key in rule.as_object().unwrap().keys().cloned().collect::<Vec<_>>() {
            let original = rule.as_object_mut().unwrap().remove(&key).unwrap();
            assert!(parse(json!([rule])).is_err(), "{rule}");
            rule[key] = original;
        }
    }
    Ok(())
}

#[tokio::test]
async fn nested_resolution_needs_outer_consent_and_interrupts_all_writes() -> Result<()> {
    let test = TestApp::new().await?;
    let (app, r) = (&test.app, &test.app.runtime);
    let profile = first_profile(app).await;
    r.put_pod(source("inner", files(COUNT, json!(["browser_resolve"]), NO_BROWSER)), false).await?;
    let mut refresh = json!({"tool":"collect","browser":{"profile":profile,"origins":["https://a.test"]}});
    let calls = json!(["capsule__inner__collect"]);
    assert!(r.check_refresh(&source("outer", files("", calls.clone(), refresh.clone()))).await.is_err());
    refresh["browser"]["blockers"] = json!([modal_rule()]);
    granted(app, "outer", COUNT, calls, refresh).await?;
    let request = summary(r, "outer").await.refresh_request.unwrap();
    assert!(request.calls.contains(&"browser_resolve".to_string()));
    let a = r.refresh_approval("outer", 2).await?;
    assert_eq!(a.blocker_rules(), request.blockers);
    assert!(a.blocker_aware());
    a.tool("browser_resolve")?;
    let (mut d, review) = r.refresh_review(&r.snapshot("outer").await?).await?.unwrap();
    d.browser.as_mut().unwrap().blockers[0].button = Some("OK".into());
    assert_ne!(d.digest(&review), a.digest);
    let tab = Uuid::new_v4();
    a.set_pending_blockers(tab, true);
    a.tool("browser_wait")?;
    a.set_pending_blockers(tab, false);
    a.check_blockers().await?;
    a.stage(
        "inner",
        &r.snapshot("inner").await?.generation,
        &BTreeMap::from([("n".into(), json!(5))]),
        true,
    )?;
    a.blocker_interrupted();
    a.set_pending_blockers(tab, false);
    assert!(a.tool("browser_resolve").is_err());
    assert!(a.stage("outer", "", &BTreeMap::new(), true).is_err());
    let conv = app.conversations.unattended_draft();
    let deps = crate::api::turn_deps(app, &conv, LlmClient::unconfigured(), None).await?;
    assert!(a.commit(&deps.turn(&conv)).await.is_err());
    assert_eq!(r.refresh_generation("inner").await?, 0);
    assert_eq!(r.refresh_generation("outer").await?, 0);
    let fresh = r.refresh_approval("outer", 2).await?;
    fresh.set_pending_blockers(tab, true);
    fresh.set_pending_blockers(Uuid::new_v4(), false);
    assert!(fresh.check_blockers().await.is_err());
    assert!(fresh.check_dialogs().is_err());
    Ok(())
}

#[tokio::test]
async fn refresh_fetch_recovers_one_bad_feed_and_commits_remaining_results() -> Result<()> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let test = TestApp::new().await?;
    let app = &test.app;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let root = format!("http://{}", listener.local_addr()?);
    let server = tokio::spawn(async move {
        let mut paths = vec![];
        for _ in 0..3 {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut data = vec![];
            while !data.ends_with(b"\r\n\r\n") {
                data.push(socket.read_u8().await.unwrap());
            }
            let path = std::str::from_utf8(&data).unwrap().split_whitespace().nth(1).unwrap();
            paths.push(path.to_string());
            if path != "/bad" {
                socket
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 1\r\nConnection: close\r\n\r\n1")
                    .await
                    .unwrap();
            }
        }
        paths
    });
    let mut files = files("", json!([]), minimal());
    let mut spec: Value = serde_json::from_str(&files["capsule.json"])?;
    spec["tools"]["collect"]["fetch"] = json!([{"url":format!("{root}/"),"methods":["GET"]}]);
    files.insert("capsule.json".into(), spec.to_string());
    files.insert(
        "collect.js".into(),
        r#"export default async (_,ctx)=>{
        const rows=[];
        for(const path of ['first','bad','last']){
          try {rows.push(await (await ctx.fetch('ROOT/'+path)).json());}
          catch(e){rows.push(e.code);}
        }
        await ctx.storage.set('rows',rows);return rows;
    }"#
        .replace("ROOT", &root),
    );
    app.runtime.put_pod(source("feeds", files), false).await?;
    allow(app, "feeds", None).await?;
    app.runtime.set_pod_permission("feeds", permission(1, Some(true)), &Policy::default()).await?;
    start(app, "feeds", 2, false).await?;
    let done = finished(app, "feeds", 2).await;
    assert_eq!(done.state, RefreshState::Succeeded, "{done:?}");
    assert_eq!(app.runtime.snapshot("feeds").await?.storage["rows"], json!([1, "FETCH_TRANSPORT", 1]));
    assert_eq!(tokio::time::timeout(Duration::from_secs(3), server).await??, ["/first", "/bad", "/last"]);
    Ok(())
}

#[tokio::test]
async fn refresh_plain_get_streams_large_feeds_and_commits_after_interrupted_body() -> Result<()> {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

    let test = TestApp::new().await?;
    let app = &test.app;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let root = format!("http://{}", listener.local_addr()?);
    let server = tokio::spawn(async move {
        let large = format!(r#"{{"data":"{}end"}}"#, "x".repeat(2 * 1024 * 1024));
        for (path, body) in [("large", large.as_str()), ("broken", "1"), ("next", "42")] {
            let (mut socket, _) = listener.accept().await?;
            let mut lines = BufReader::new(&mut socket).lines();
            assert_eq!(lines.next_line().await?.unwrap(), format!("GET /{path} HTTP/1.1"));
            while !lines.next_line().await?.unwrap().is_empty() {}
            // A valid JSON prefix must not pass as a complete response on early EOF.
            let len = body.len() + usize::from(path == "broken");
            let head = format!("HTTP/1.1 200 OK\r\nContent-Length: {len}\r\nConnection: close\r\n\r\n");
            socket.write_all(head.as_bytes()).await?;
            socket.write_all(body.as_bytes()).await?;
            socket.shutdown().await?;
        }
        Ok::<_, std::io::Error>(())
    });

    let mut files = files("", json!([]), minimal());
    let mut spec: Value = serde_json::from_str(&files["capsule.json"])?;
    spec["tools"]["collect"]["fetch"] = json!([{"url":format!("{root}/"),"methods":["GET"]}]);
    files.insert("capsule.json".into(), spec.to_string());
    files.insert(
        "collect.js".into(),
        r#"export default async (_, ctx) => {
          const response = await ctx.fetch('ROOT/large');
          if (!(response.body instanceof ReadableStream)) throw Error('expected a stream');
          const copy = response.clone();
          const text = await response.text();
          const {data} = await copy.json();
          const rows = [text === JSON.stringify({data}), data === 'x'.repeat(2 * 1024 * 1024) + 'end'];
          const broken = await ctx.fetch('ROOT/broken');
          try { rows.push(await broken.json()); }
          catch (e) { rows.push(e.code); }
          rows.push(await (await ctx.fetch('ROOT/next')).json());
          await ctx.storage.set('rows', rows);
          return rows;
        }"#
        .replace("ROOT", &root),
    );
    let id = "large-feeds";
    app.runtime.put_pod(source(id, files), false).await?;
    allow(app, id, None).await?;
    app.runtime.set_pod_permission(id, permission(1, Some(true)), &Policy::default()).await?;
    start(app, id, 2, false).await?;
    let done = finished(app, id, 2).await;
    assert_eq!(done.state, RefreshState::Succeeded, "{done:?}");
    tokio::time::timeout(Duration::from_secs(3), server).await???;
    assert_eq!(
        app.runtime.snapshot(id).await?.storage["rows"],
        json!([true, true, "FETCH_READ_INTERRUPTED", 42])
    );
    Ok(())
}

#[tokio::test]
async fn bridge_stream_large_post_is_committed_once_and_bound_to_session() -> Result<()> {
    use base64::{Engine, engine::general_purpose::STANDARD};
    let test = TestApp::new().await?;
    let app = &test.app;
    let mut parts = files("", json!([]), NO_BROWSER);
    parts.insert("server.js".into(),r#"export default {async fetch(req,e){
        await e.storage.set('n',(await e.storage.get('n')??0)+1);
        return new Response(new Uint8Array(10*1024*1024+1).fill(255),{headers:{'content-type':'application/octet-stream'}});
    }}"#.into());
    app.runtime.put_pod(source("bridge", parts), false).await?;
    let (_, token) = test.root.store.create_session("bridge", None).await?;
    let (_, other) = test.root.store.create_session("other", None).await?;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let url = format!("http://{}/api/capsules/bridge/browser", listener.local_addr()?);
    let router = crate::api::router(test.root.clone());
    let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    let http = reqwest::Client::new();
    let input =
        json!({"revision":1,"generation":0,"stream":true,"request":{"method":"POST","path":"/api/blob"}});
    let head = http
        .post(&url)
        .bearer_auth(&token)
        .json(&input)
        .send()
        .await?
        .error_for_status()?
        .json::<Value>()
        .await?;
    assert_eq!(head["generation"], 1, "{head}");
    assert_eq!(head["response"]["body"], "");
    let stream = head["stream"].as_str().context("missing stream")?;
    let pull = |part: u64| {
        http.post(format!("{url}/stream"))
            .json(&json!({"revision":1,"part":part,"cancel":false,"stream":stream}))
    };
    assert_eq!(pull(0).bearer_auth(&other).send().await?.status(), 409);
    let mut count = 0;
    let mut part = 0;
    loop {
        let value = pull(part).bearer_auth(&token).send().await?.error_for_status()?.json::<Value>().await?;
        if value["done"] == true {
            break;
        }
        let bytes = STANDARD.decode(value["chunk"].as_str().unwrap())?;
        assert!(bytes.iter().all(|b| *b == 255));
        count += bytes.len();
        part += 1;
    }
    assert_eq!(count, 10 * 1024 * 1024 + 1);
    assert_eq!(pull(part).bearer_auth(&token).send().await?.status(), 409);
    assert_eq!(app.runtime.snapshot("bridge").await?.storage["n"], 1);
    server.abort();
    Ok(())
}
