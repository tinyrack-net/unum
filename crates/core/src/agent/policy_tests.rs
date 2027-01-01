use super::*;
use crate::{api::turn_deps, policy, test_app::TestApp};
use Decision::*;
use unum_proto::client::{CoreToClient, RequestResponse};

#[tokio::test]
async fn selected_profile_controls_registry_and_scheduler_reads() -> Result<()> {
    let test = TestApp::new().await?;
    let app = &test.app;
    let conv = app.conversations.create("policy", None).await?;
    let mut global = app.store.policy().await?;
    global.rules.insert("schedule_list".into(), Deny);
    let saved = app.store.set_policy(global).await?;
    let mut profiles = app.store.agent_profiles().await?;
    let mut selected = profiles.agents[0].clone();
    selected.name = "Selected".into();
    selected.id = Uuid::new_v4();
    selected.permissions.insert("schedule_list".into(), Auto);
    let id = selected.id;
    profiles.agents.push(selected);
    let mut profiles = app.store.set_agent_profiles(profiles).await?;
    let deps = turn_deps(app, &conv, LlmClient::unconfigured(), Some(id)).await?;
    let turn = deps.turn(&conv);
    assert_eq!(turn.current_policy().await?, turn.policy);
    let registry = registry(&turn).await?;
    assert!(
        registry.catalog.contains("schedule_list")
            || registry.specs.iter().any(|s| s.function.name == "schedule_list")
    );
    let args = json!({});
    authorize(&turn, &registry.mcp, "schedule_list", &args, None).await?;
    assert_eq!(crate::scheduler::tools::call(&turn, "schedule_list", &args).await?, "[]");
    profiles.agents.last_mut().unwrap().permissions.clear();
    app.store.set_agent_profiles(profiles).await?;
    assert!(crate::scheduler::tools::call(&turn, "schedule_list", &args).await.is_err());
    assert_eq!(app.store.policy().await?, saved);
    Ok(())
}

#[tokio::test]
async fn worker_intersects_live_profiles_and_original_restrictions() -> Result<()> {
    let test = TestApp::new().await?;
    let app = &test.app;
    let conv = app.conversations.create("worker", None).await?;
    let mut global = app.store.policy().await?;
    global.rules.insert("time_now".into(), Deny);
    app.store.set_policy(global).await?;
    let mut profiles = app.store.agent_profiles().await?;
    profiles.agents[0].permissions = [("time_now".into(), Auto), ("env_list".into(), Ask)].into();
    let mut child = profiles.agents[0].clone();
    child.id = Uuid::new_v4();
    child.name = "Worker".into();
    child.permissions = [("time_now".into(), Auto), ("file_read".into(), Deny)].into();
    profiles.agents.push(child.clone());
    let mut profiles = app.store.set_agent_profiles(profiles).await?;
    let deps = turn_deps(app, &conv, LlmClient::unconfigured(), None).await?;
    let mut turn = deps.turn(&conv);
    turn.policy.delegated_by = Some(turn.agent_id);
    turn.agent_id = child.id;
    policy::delegate(&mut turn.policy, &child.permissions);
    let decide = |p: &Policy, key| policy::decide(p, key, None, false, &Value::Null);
    assert_eq!(turn.current_policy().await?, turn.policy);
    assert_eq!(decide(&turn.policy, "time_now"), Auto);
    profiles.agents[0].permissions.clear();
    profiles.agents[1].permissions.remove("file_read");
    let mut profiles = app.store.set_agent_profiles(profiles).await?;
    let live = turn.current_policy().await?;
    assert_eq!(decide(&live, "time_now"), Deny);
    assert_eq!(decide(&live, "env_list"), Ask);
    assert_eq!(decide(&live, "file_read"), Deny);
    profiles.agents[1].allow_subagent = false;
    app.store.set_agent_profiles(profiles).await?;
    assert!(turn.current_policy().await.is_err());
    Ok(())
}

#[tokio::test]
async fn worker_file_send_requires_parent_approval_and_publishes_only_to_parent() -> Result<()> {
    use crate::subagents::{Coordinator, Worker};
    let test = TestApp::new().await?;
    let app = &test.app;
    let parent = app.conversations.create("owner", None).await?;
    let child = parent.child("private task".into());
    let coordinator = Coordinator::default();
    let dirty = std::sync::atomic::AtomicBool::new(false);
    let worker = Worker::test_worker(&parent, &coordinator, &dirty);
    let mut profiles = app.store.agent_profiles().await?;
    profiles.agents[0].permissions.insert("file_send".into(), Ask);
    let mut profile = profiles.agents[0].clone();
    profile.id = Uuid::new_v4();
    profile.name = "Worker".into();
    profile.permissions.insert("file_send".into(), Auto);
    profiles.agents.push(profile.clone());
    let mut profiles = app.store.set_agent_profiles(profiles).await?;
    let deps = turn_deps(app, &parent, LlmClient::unconfigured(), None).await?;
    let mut turn = deps.turn(&child);
    turn.policy.delegated_by = Some(turn.agent_id);
    turn.agent_id = profile.id;
    policy::delegate(&mut turn.policy, &profile.permissions);
    let manifest = registry(&turn).await?;
    assert!(manifest.capabilities.has("file_send"));
    let runner = Runner { turn: &turn, manifest: &manifest, system: "", worker: Some(&worker) };
    let mut host = CodeHost::new(&runner);
    let args = json!({"files":[{"name":"report.txt","text":"delivered"}]});
    assert!(authorize(&turn, &manifest.mcp, "file_send", &args, None).await.is_err());
    let mut events = parent.open().events;
    let answer = async {
        let CoreToClient::Request { id, request } = events.recv().await? else { panic!() };
        let RequestKind::Approval {
            tool,
            arguments,
            summary,
            remember_chat: false,
            remember_service: false,
            ..
        } = request
        else {
            panic!()
        };
        assert_eq!(tool, "file_send");
        assert_eq!(arguments, args);
        assert!(summary.contains("Report") && summary.contains("Files"));
        assert!(app.attachments.list(parent.id).await?.is_empty());
        parent.respond(&app.vault, id, RequestResponse::Approve).await
    };
    let request = host.invoke("file_send", args.clone());
    let (result, response) =
        tokio::time::timeout(std::time::Duration::from_secs(5), async { tokio::join!(request, answer) })
            .await?;
    response?;
    let published: Value = serde_json::from_str(&result?)?;
    let files = app.attachments.list(parent.id).await?;
    assert_eq!(files.len(), 1);
    assert_eq!(published[0]["id"], json!(files[0].id));
    assert!(app.attachments.list(child.id).await?.is_empty());
    assert!(parent.active_history().2.is_empty());
    profiles.agents[0].permissions.insert("file_send".into(), Deny);
    app.store.set_agent_profiles(profiles).await?;
    assert!(host.dispatch("file_send", &args).await.is_err());
    assert_eq!(app.attachments.list(parent.id).await?.len(), 1);
    drop(host);
    turn.policy = turn.current_policy().await?;
    assert!(!registry(&turn).await?.capabilities.has("file_send"));
    Ok(())
}

#[tokio::test]
async fn profile_ask_ignores_chat_grants_and_rejects_stale_approval() -> Result<()> {
    let test = TestApp::new().await?;
    let app = &test.app;
    let conv = app.conversations.create("approval", None).await?;
    let mut global = app.store.policy().await?;
    global.rules.insert("time_now".into(), Deny);
    let saved = app.store.set_policy(global).await?;
    let mut profiles = app.store.agent_profiles().await?;
    profiles.agents[0].permissions.insert("time_now".into(), Ask);
    let mut profiles = app.store.set_agent_profiles(profiles).await?;
    let deps = turn_deps(app, &conv, LlmClient::unconfigured(), None).await?;
    let turn = deps.turn(&conv);
    let registry = registry(&turn).await?;
    conv.grant(saved.revision, turn.grant_key(&turn.policy, "time_now:None"));
    let mut events = conv.open().events;
    let answer = async {
        let CoreToClient::Request { id, request } = events.recv().await? else { panic!() };
        assert!(matches!(
            request,
            RequestKind::Approval { remember_chat: false, remember_service: false, .. }
        ));
        profiles.agents[0].permissions.clear();
        app.store.set_agent_profiles(profiles).await?;
        conv.respond(&app.vault, id, RequestResponse::Approve).await
    };
    let args = json!({});
    let request = authorize(&turn, &registry.mcp, "time_now", &args, None);
    let (result, response) =
        tokio::time::timeout(std::time::Duration::from_secs(5), async { tokio::join!(request, answer) })
            .await?;
    response?;
    assert!(result.unwrap_err().to_string().contains("Permissions changed"));
    assert_eq!(app.store.policy().await?, saved);
    Ok(())
}

#[tokio::test]
async fn two_agents_can_maintain_different_capsules_without_crossing_ids() -> Result<()> {
    let test = TestApp::new().await?;
    let app = &test.app;
    let conv = app.conversations.create("capsule permissions", None).await?;
    let mut policy = app.store.policy().await?;
    policy.rules.insert("capsule:edit".into(), Deny);
    policy.rules.insert("capsule:delete".into(), Deny);
    app.store.set_policy(policy).await?;
    let mut profiles = app.store.agent_profiles().await?;
    let mut maintainer = profiles.agents[0].clone();
    let first = maintainer.id;
    maintainer.id = Uuid::new_v4();
    maintainer.name = "Maintainer".into();
    let second = maintainer.id;
    maintainer.permissions = [
        ("capsule:edit:one".into(), Auto),
        ("capsule:delete:one".into(), Auto),
        ("capsule:read:two".into(), Deny),
    ]
    .into();
    profiles.agents.push(maintainer);
    app.store.set_agent_profiles(profiles).await?;
    let call = async |agent: Uuid, name: &str, args: Value| -> Result<String> {
        let deps = turn_deps(app, &conv, LlmClient::unconfigured(), Some(agent)).await?;
        let turn = deps.turn(&conv);
        let p = registry(&turn).await?;
        let runner = Runner { turn: &turn, manifest: &p, system: "", worker: None };
        let mut host = CodeHost::new(&runner);
        crate::runtime::call(&mut host, &turn, name, &args).await
    };
    let save = |id: &str, rev: i64| json!({"capsule":id,"revision":rev,"title":"Demo","code":"export default ()=>'<p>ok</p>'"});
    let delete = |id: &str, rev: i64| json!({"capsule":id,"revision":rev,"generation":0});
    for id in ["one", "two"] {
        call(first, "capsule_save", save(id, 0)).await?;
    }
    assert!(call(first, "capsule_save", save("one", 1)).await.is_err());
    assert!(call(first, "capsule_delete", delete("one", 1)).await.is_err());
    assert!(call(second, "capsule_save", save("two", 1)).await.is_err());
    assert!(call(second, "capsule_delete", delete("two", 1)).await.is_err());
    assert!(call(second, "capsule_read", json!({"capsule":"two"})).await.is_err());
    let visible: Value = serde_json::from_str(&call(second, "capsule_list", json!({"library":true})).await?)?;
    assert_eq!(visible.as_array().unwrap().len(), 1);
    assert_eq!(visible[0]["id"], "one");
    call(second, "capsule_save", save("one", 1)).await?;
    assert!(call(second, "capsule_delete", delete("one", 1)).await.is_err());
    call(second, "capsule_delete", delete("one", 2)).await?;
    assert!(app.runtime.pod_source("one").await.is_err());
    assert_eq!(app.runtime.pod_source("two").await?.revision, 1);
    let profiles = app.store.agent_profiles().await?;
    let rules = &profiles.resolve(Some(second)).permissions;
    assert!(!rules.contains_key("capsule:edit:one") && !rules.contains_key("capsule:delete:one"));
    assert_eq!(rules.get("capsule:read:two"), Some(&Deny));
    Ok(())
}

#[tokio::test]
async fn manifest_round_trip_does_not_retain_hidden_tools_or_grant_dependencies() -> Result<()> {
    let test = TestApp::new().await?;
    let app = &test.app;
    let conv = app.conversations.create("manifest", None).await?;
    let mut deps = turn_deps(app, &conv, LlmClient::unconfigured(), None).await?;
    let original = deps.policy.clone();
    let (initial, all) = prepare(&deps.turn(&conv)).await?;
    assert!(all.capabilities.has("runtime_run"));
    deps.policy.rules.insert("*".into(), Deny);
    let (plain, empty) = prepare(&deps.turn(&conv)).await?;
    assert!(empty.specs.is_empty() && empty.catalog.names().next().is_none());
    assert!(!plain.contains("runtime_run") && !plain.contains("Enabled skills:"));
    deps.policy.rules.insert("file_read".into(), Ask);
    let (_, read) = prepare(&deps.turn(&conv)).await?;
    assert_eq!(read.capabilities.names().collect::<Vec<_>>(), ["file_read"]);
    assert!(read.catalog.resolve(&read.specs, "file_send", "{}").is_err());
    assert!(!read.skills.contains("runtime"));
    deps.policy = original;
    let (restored, again) = prepare(&deps.turn(&conv)).await?;
    assert_eq!(initial, restored);
    assert_eq!(all.capabilities, again.capabilities);
    Ok(())
}

// Only Chromium is simulated: use the real capsule principal, catalog, browser hub and DOM projection.
async fn search_browser(
    socket: axum::extract::ws::WebSocket,
    captures: std::sync::Arc<std::sync::atomic::AtomicUsize>,
) {
    use axum::extract::ws::Message;
    let mut socket = socket;
    let mut url = json!("about:blank");
    while let Some(Ok(Message::Text(msg))) = socket.recv().await {
        let req: Value = serde_json::from_str(&msg).unwrap();
        let result = match req["method"].as_str().unwrap() {
            "Target.createBrowserContext" => json!({"browserContextId":"ctx"}),
            "Target.createTarget" => json!({"targetId":"page"}),
            "Target.getTargetInfo" => json!({"targetInfo":{"targetId":"page","browserContextId":"ctx"}}),
            "Page.getFrameTree" => json!({"frameTree":{"frame":{"id":"page","loaderId":"doc","url":url}}}),
            "Page.navigate" => {
                url = req["params"]["url"].clone();
                let loaded = json!({"method":"Page.loadEventFired","params":{}});
                if socket.send(Message::Text(loaded.to_string().into())).await.is_err() {
                    break;
                }
                json!({"frameId":"page"})
            }
            "Accessibility.getFullAXTree" => json!({"nodes":[]}),
            "Page.createIsolatedWorld" => json!({"executionContextId":1}),
            "Runtime.evaluate" => json!({"result":{"objectId":"body"}}),
            "Runtime.callFunctionOn" => json!({"result":{"value":[]}}),
            "DOMSnapshot.captureSnapshot" => {
                captures.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                json!({"strings":["HTML","BODY","A","#text","visible","1","none","read-only","class","hit","Search result"],
                    "documents":[{"nodes":{
                        "parentIndex":[-1,0,1,2,3],"nodeName":[-1,0,1,2,3],"nodeType":[9,1,1,1,3],
                        "backendNodeId":[1,2,3,4,5],"attributes":[[],[],[],[8,9],[]],
                        "shadowRootType":{"index":[]},"pseudoType":{"index":[]}},
                        "layout":{"nodeIndex":[1,2,3,4],"styles":[[4,5,4,6,7],[4,5,4,6,7],[4,5,4,6,7],[4,5,4,6,7]],
                            "bounds":[[],[],[],[0,0,10,10]],"text":[-1,-1,-1,10]}}]})
            }
            _ => json!({}),
        };
        let reply = json!({"id":req["id"],"result":result});
        if socket.send(Message::Text(reply.to_string().into())).await.is_err() {
            break;
        }
    }
}

#[tokio::test]
async fn websearch_capsule_dom_snapshot_respects_tool_and_profile_access() -> Result<()> {
    use crate::runtime::access;
    use axum::{
        Json, Router,
        extract::ws::WebSocketUpgrade,
        routing::{any, get},
    };
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    let captures = Arc::new(AtomicUsize::new(0));
    let hits = captures.clone();
    let cdp = Router::new()
        .route(
            "/json/version",
            get(|| async { Json(json!({"webSocketDebuggerUrl":"ws://localhost/devtools/browser/test"})) }),
        )
        .route(
            "/devtools/{*path}",
            any(move |ws: WebSocketUpgrade| async move {
                ws.on_upgrade(move |socket| search_browser(socket, hits))
            }),
        );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let url = format!("http://{}", listener.local_addr()?);
    let server = tokio::spawn(async move { axum::serve(listener, cdp).await.unwrap() });
    let test = TestApp::open(&unum_test_db::fresh().await?, Some(url)).await?;
    let app = &test.app;
    let conv = app.conversations.create("websearch", None).await?;
    let profile = app.browsers.profile_settings(&app.vault).await?[0].id;
    let mut policy = app.store.policy().await?;
    for key in ["browser_open", "browser_snapshot", "browser_site", "browser_action_url"] {
        policy.rules.insert(key.into(), Auto);
    }
    app.store.set_policy(policy).await?;
    let manifest = json!({"permissions":{"profiles":["search"]},"tools":{"lookup":{
        "description":"Lookup","entry":"lookup.js","calls":["browser_open","browser_snapshot"],
        "inputSchema":{"type":"object"}
    }}});
    let source = serde_json::from_value(json!({"id":"websearch","title":"Web search","revision":0,
        "files":{"capsule.json":manifest.to_string(),"lookup.js":"export default async () => 1",
            "server.js":"export default {fetch(){return Response.json(null)}}"}}))?;
    app.runtime.put_pod(source, false).await?;
    let mut grant = access::load(app, "websearch").await?;
    grant.profiles.insert("search".into(), Some(profile.to_string()));
    grant.tools.insert("browser_open".into(), "allow".into());
    grant.tools.insert("browser_snapshot".into(), "allow".into());
    let mut grant = access::save(app, "websearch", grant).await?;
    let deps = turn_deps(app, &conv, LlmClient::unconfigured(), None).await?;
    let turn = deps.turn(&conv);
    let manifest = registry(&turn).await?;
    let runner = Runner { turn: &turn, manifest: &manifest, system: "", worker: None };
    let mut host = CodeHost::new(&runner);
    host.enter("websearch").await?;
    // Keep the large browser dispatch futures off the test thread stack in debug builds.
    Box::pin(host.invoke("browser_open", json!({"profile":"search","url":"https://search.example/"})))
        .await?;
    let args = json!({"profile":"search","format":"dom"});
    let outline = Box::pin(host.invoke("browser_snapshot", args.clone())).await?;
    assert!(outline.contains(r#"text="Search result""#), "{outline}");
    assert_eq!(captures.load(Ordering::SeqCst), 1);
    let raw = json!({"profile":profile,"format":"dom"});
    let err = Box::pin(host.invoke("browser_snapshot", raw)).await.unwrap_err();
    assert!(err.to_string().contains("bound profile alias"), "{err}");
    grant.tools.insert("browser_snapshot".into(), "deny".into());
    access::save(app, "websearch", grant).await?;
    let err = Box::pin(host.invoke("browser_snapshot", args.clone())).await.unwrap_err();
    assert!(err.to_string().contains("access changed"), "{err}");
    let mut fresh = CodeHost::new(&runner);
    fresh.enter("websearch").await?;
    let err = Box::pin(fresh.invoke("browser_snapshot", args)).await.unwrap_err();
    assert!(err.to_string().contains("does not allow browser_snapshot"), "{err}");
    assert_eq!(captures.load(Ordering::SeqCst), 1);
    server.abort();
    Ok(())
}

#[tokio::test]
async fn standing_read_belongs_to_one_agent_and_never_changes_global_rules() -> Result<()> {
    let test = TestApp::new().await?;
    let app = &test.app;
    let conv = app.conversations.create("approval", None).await?;
    let mut global = app.store.policy().await?;
    global.rules.insert("time_now".into(), Ask);
    let saved = app.store.set_policy(global).await?;
    let deps = turn_deps(app, &conv, LlmClient::unconfigured(), None).await?;
    let turn = deps.turn(&conv);
    let manifest = registry(&turn).await?;
    let mut events = conv.open().events;
    let answer = async {
        let CoreToClient::Request { id, request } = events.recv().await? else { panic!() };
        assert!(matches!(request, RequestKind::Approval {
            subject: Some(ApprovalSubject::Agent { id, .. }), remember_chat: true,
            remember_tool: true, remember_service: false, ..
        } if id == turn.agent_id));
        assert!(conv.respond(&app.vault, id, RequestResponse::ApproveService).await.is_err());
        conv.respond(&app.vault, id, RequestResponse::ApproveTool).await
    };
    let args = json!({});
    let request = authorize(&turn, &manifest.mcp, "time_now", &args, None);
    let (result, response) =
        tokio::time::timeout(std::time::Duration::from_secs(5), async { tokio::join!(request, answer) })
            .await?;
    response?;
    result?;
    assert_eq!(app.store.policy().await?, saved);
    let decide = |p: &Policy| policy::decide(p, "time_now", None, false, &args);
    let mut p = turn.current_policy().await?;
    assert_eq!(decide(&p), Auto);
    assert_eq!(decide(&saved), Ask);
    p.rules.insert("time_now".into(), Deny);
    assert_eq!(decide(&p), Deny);
    let mut profiles = app.store.agent_profiles().await?;
    profiles.agents[0].permissions.remove("read:time_now");
    app.store.set_agent_profiles(profiles).await?;
    assert_eq!(decide(&turn.current_policy().await?), Ask);
    Ok(())
}

#[test]
fn standing_service_read_is_not_a_write_or_a_delegated_grant() {
    let mut p = Policy::default();
    let service = "service:example:6563686f";
    p.rules.insert("service:example:*".into(), Ask);
    p.agent_overrides.insert(format!("read:{service}"), Auto);
    let decide =
        |p: &Policy, read| policy::decide(p, "mcp__example__echo", Some(service), read, &Value::Null);
    assert_eq!(decide(&p, true), Auto);
    assert_eq!(decide(&p, false), Ask);
    p.delegated_by = Some(Uuid::new_v4());
    assert_eq!(decide(&p, true), Ask);
    p.delegated_by = None;
    p.agent_overrides.insert(service.into(), Ask);
    assert_eq!(decide(&p, true), Ask);
    p.agent_overrides.clear();
    p.agent_overrides.insert(format!("read:{service}"), Auto);
    p.rules.insert("service:example:*".into(), Deny);
    assert_eq!(decide(&p, true), Deny);
}
