use super::*;
use crate::{
    App, Args,
    chat::Conversation,
    db::Db,
    llm::LlmClient,
    policy::{Mode, lookup},
    store::Store,
    tenants::Accounts,
};
use clap::Parser;
use serde_json::json;
use std::{collections::BTreeSet, sync::Arc};
use unum_proto::{
    client::GoalStatus,
    device::DeviceTool,
    mcp::McpAccess,
    skills::{PutSkill, SkillAccess, SkillSource},
};
use uuid::Uuid;

const CODE: &str = "TEST-CODE";
const WRAPPERS: [&str; 2] = ["tool_search", "tool_execute"];

struct Fixture {
    app: Arc<UserScope>,
    root: Arc<App>,
    server: Uuid,
    _dir: tempfile::TempDir,
}

impl Fixture {
    /// Everything that can be offered is present, including a capsule tool, a
    /// device tool and an MCP server with a read and a write.
    async fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let mut args = Args::parse_from(["unum-server", "--setup-code", CODE]);
        args.data_dir = dir.path().into();
        args.browser_backend = None;
        // Never contacted: only makes browser tools available.
        args.browser_cdp_url = Some("http://127.0.0.1:9222".into());
        let db =
            Db::connect(&unum_test_db::for_path(&dir.path().join("core.db")).await.unwrap()).await.unwrap();
        let store = Store::new(db.clone());
        let auth = crate::api::oidc::Auth::load().unwrap();
        let hub = env_hub::Environments::open(dir.path().join("environments"), None).await.unwrap();
        let (vault, browser) = ::vault::Vault::open(dir.path().join("vault"), None, None).await.unwrap();
        let accounts = Accounts::load(&store, &auth).await.unwrap();
        let root =
            App::assemble(args, db, store, auth, (accounts, hub, vault, browser), CODE.into()).await.unwrap();
        let app = root.for_owner(crate::PRIMARY);
        let server = Uuid::new_v4();
        let owner = crate::PRIMARY.to_string();
        let tools = json!([
            {"name":"list items","description":"Lists","read_only":true},
            {"name":"buy","description":"Buys","read_only":false}
        ]);
        sqlx::query(
            "INSERT INTO mcp_servers(owner_id,id,name,title,url,auth,enabled,source,tools,tools_at,created_at,updated_at) \
             VALUES ($1,$2,'shop','Shop','unreachable','none',1,'user',$3,1,1,1)",
        )
        .bind(&owner)
        .bind(server.to_string())
        .bind(tools.to_string())
        .execute(&app.store.db.pool)
        .await
        .unwrap();
        let manifest = json!({"tools":{"lookup":{"entry":"lookup.js","description":"Looks up","inputSchema":{"type":"object"}}}});
        let files = json!({"capsule.json":manifest.to_string(),"lookup.js":"export default () => 1"});
        sqlx::query(
            "INSERT INTO capsule_projects(owner_id,id,title,code,files,epoch,has_view) VALUES($1,'demo','Demo','',$2,'x',0)",
        )
        .bind(&owner)
        .bind(files.to_string())
        .execute(&app.store.db.pool)
        .await
        .unwrap();
        let skill: PutSkill =
            serde_json::from_value(json!({"name":"mine","description":"Mine","body":"Text"})).unwrap();
        app.skills.put(None, skill, SkillSource::User).await.unwrap();
        let tool = DeviceTool {
            name: "beep".into(),
            description: "Beep".into(),
            parameters: json!({"type":"object","properties":{}}),
        };
        let (tx, _) = tokio::sync::mpsc::channel(1);
        app.devices.connect((Uuid::new_v4(), "Phone"), "android".into(), String::new(), None, vec![tool], tx);
        Self { app, root, server, _dir: dir }
    }

    async fn advertised(&self, conv: &Conversation, delegated: bool) -> Vec<(String, Option<String>, bool)> {
        let llm = LlmClient::new(String::new(), None, String::new());
        let mut deps = crate::api::turn_deps(&self.app, conv, llm, None).await.unwrap();
        deps.session = Some(Uuid::new_v4());
        deps.skill_access = SkillAccess::ReadWrite;
        deps.mcp_access = McpAccess::Manage;
        deps.instructions.enabled = true;
        deps.instructions.agent_edit = true;
        deps.policy.delegated_by = delegated.then_some(deps.agent_id);
        agent::advertised(&deps.turn(conv)).await.unwrap()
    }

    /// The union over every state that changes which tools are offered.
    async fn all_advertised(&self) -> Vec<(String, Option<String>, bool)> {
        let conv = self.app.conversations.draft(None);
        let mut all = self.advertised(&conv, false).await;
        for status in [GoalStatus::Active, GoalStatus::Paused, GoalStatus::Completed] {
            conv.set_goal_status(status);
            all.extend(self.advertised(&conv, false).await);
        }
        let mut worker = conv.child("task".into());
        worker.background_worker = true;
        all.extend(self.advertised(&worker, true).await);
        all.retain(|(name, ..)| !WRAPPERS.contains(&name.as_str()));
        all
    }

    async fn save(&self, mode: Mode, rules: &[(&str, Decision)]) -> Policy {
        let revision = self.app.store.policy().await.unwrap().revision;
        let rules = rules.iter().map(|(k, d)| (k.to_string(), *d)).collect();
        self.app.store.set_policy(Policy { mode, rules, revision, ..Default::default() }).await.unwrap()
    }

    async fn list(&self) -> BTreeMap<String, PolicyTool> {
        list(&self.app).await.unwrap().into_iter().map(|t| (t.key.clone(), t)).collect()
    }
}

#[tokio::test]
async fn catalog_covers_every_advertised_tool_even_when_unavailable() {
    let f = Fixture::new().await;
    f.save(Mode::Auto, &[]).await;
    let advertised: BTreeSet<String> =
        f.all_advertised().await.into_iter().map(|(name, key, _)| key.unwrap_or(name)).collect();
    let before = f.list().await;
    let missing: Vec<_> = advertised.iter().filter(|key| !before.contains_key(*key)).collect();
    assert!(missing.is_empty(), "missing from the catalog: {missing:?}");

    // The other direction: only permissions without a tool are extra.
    let extra: BTreeSet<_> =
        before.keys().filter(|key| !advertised.contains(*key)).map(String::as_str).collect();
    let expected = browser::PERMISSIONS.map(|(key, _)| key);
    assert_eq!(extra, expected.into_iter().chain(["device_location", "env_service:*"]).collect());

    // Blocking everything or disabling a server hides tools from the agent only.
    f.save(Mode::Ask, &[("*", Decision::Deny)]).await;
    assert!(f.app.mcp.set_enabled(f.server, false).await.unwrap());
    let blocked = f.list().await;
    assert!(blocked.keys().eq(before.keys()));
    assert!(blocked.values().all(|t| t.global == Decision::Deny));

    // Another account has the same built-ins and none of this one's services.
    let other = list(&f.root.for_owner(Uuid::new_v4())).await.unwrap();
    let keys: BTreeSet<_> = other.iter().map(|t| t.key.as_str()).collect();
    for tool in agent::builtins() {
        assert!(keys.contains(tool.function.name.as_str()));
    }
    assert!(
        !keys
            .iter()
            .any(|k| { k.starts_with("service:") || k.starts_with("capsule__") || *k == "device_beep" })
    );
}

#[tokio::test]
async fn keys_are_unique_sorted_and_owned_by_their_group() {
    let f = Fixture::new().await;
    let tools = list(&f.app).await.unwrap();
    assert!(tools.windows(2).all(|w| w[0].key < w[1].key), "sorted without duplicates");
    assert_eq!(tools, list(&f.app).await.unwrap());
    for t in &tools {
        assert!(!WRAPPERS.contains(&t.key.as_str()));
        assert!(!t.description.is_empty(), "{}", t.key);
        for rule in [Decision::Ask, Decision::Deny] {
            let rules = BTreeMap::from([(t.group.clone(), rule)]);
            assert_eq!(lookup(&rules, &t.key), Some(rule), "{} is outside {}", t.key, t.group);
        }
    }
    let names: BTreeSet<_> = agent::builtins().into_iter().map(|s| s.function.name).collect();
    assert_eq!(names.len(), agent::builtins().len(), "duplicate built-in");

    let tools = f.list().await;
    let service = format!("service:{}:", f.server);
    let buy = format!("{service}{}", hex::encode("buy"));
    let items = format!("{service}{}", hex::encode("list items"));
    let service = format!("{service}*");
    for (key, group) in [
        ("env_exec", "env_*"),
        ("file_read", "file_*"),
        ("browser_tabs", "browser_*"),
        ("browser_share", "browser_*"),
        ("device_beep", "device_*"),
        ("device_location", "device_*"),
        ("subagent_resume", "subagent_*"),
        ("skill_edit", "skill_*"),
        ("notes_write", "notes_*"),
        ("instructions_write", "instructions_*"),
        ("chats_read", "chats_*"),
        ("goal_control", "goal_*"),
        ("schedule_run", "schedule_*"),
        ("capsule_save", "capsule_*"),
        ("capsule_delete", "capsule_*"),
        ("capsule__demo__lookup", "capsule__*"),
        ("runtime_run", "*"),
        ("time_now", "*"),
        ("mcp_add", "*"),
        ("env_service:*", "env_*"),
        (buy.as_str(), service.as_str()),
        (items.as_str(), service.as_str()),
    ] {
        assert_eq!(tools[key].group, group, "{key}");
    }
    assert!(tools[&items].read_only && !tools[&buy].read_only);
    assert!(tools["env_list"].read_only && !tools["env_exec"].read_only);
}

#[tokio::test]
async fn global_matches_what_enforcement_decides() {
    use Decision::*;
    let f = Fixture::new().await;
    f.save(Mode::Auto, &[]).await;
    // Collected without rules, so blocked tools are compared too.
    let advertised = f.all_advertised().await;
    let service = format!("service:{}:*", f.server);
    let buy = mcp_tools::service_key(f.server, "buy");
    let items = mcp_tools::service_key(f.server, "list items");
    let read = format!("read:{items}");
    let wildcard =
        [("*", Ask), ("env_*", Deny), ("env_list", Auto), ("browser_*", Auto), ("browser_click", Ask)];
    let services = [("*", Deny), (service.as_str(), Ask), (buy.as_str(), Auto), (read.as_str(), Auto)];
    let nested = [("subagent_run", Ask), ("file_read", Deny), ("capsule_*", Deny), ("env_service:*", Ask)];
    for mode in [Mode::Auto, Mode::Smart, Mode::Ask, Mode::Deny] {
        for rules in [&[][..], &wildcard, &services, &nested] {
            let policy = f.save(mode, rules).await;
            let tools = f.list().await;
            for (name, key, read) in &advertised {
                let expected = if name.starts_with("capsule_") && !name.starts_with("capsule__") {
                    crate::runtime::capsule_operation(&policy, name, &Value::Null, None, false)
                } else if browser::confirms(name) {
                    browser_consent(&policy, name)
                } else {
                    decide(&policy, name, key.as_deref(), *read, &Value::Null)
                };
                let listed = &tools[key.as_ref().unwrap_or(name)];
                assert_eq!(listed.global, expected, "{name} in {mode:?} with {rules:?}");
            }
            for (key, _) in browser::PERMISSIONS {
                assert_eq!(tools[key].global, browser_consent(&policy, key), "{key} in {mode:?}");
            }
        }
    }

    // Fixed expectations, so this does not only compare one function to itself.
    let check = async |mode, rules: &[(&str, Decision)], expected: &[(&str, Decision)]| {
        f.save(mode, rules).await;
        let tools = f.list().await;
        for (key, decision) in expected {
            assert_eq!(tools[*key].global, *decision, "{key} in {mode:?} with {rules:?}");
        }
    };
    let (buy, items) = (buy.as_str(), items.as_str());
    check(
        Mode::Auto,
        &[],
        &[("browser_dialog", Auto), ("browser_resolve", Auto), ("browser_blockers", Auto)],
    )
    .await;
    check(
        Mode::Auto,
        &[("browser_click", Deny), ("browser_dialog", Ask)],
        &[("browser_dialog", Ask), ("browser_resolve", Deny), ("browser_blockers", Auto)],
    )
    .await;
    check(Mode::Auto, &[], &[("env_exec", Auto), (buy, Auto), ("browser_share", Auto)]).await;
    check(
        Mode::Smart,
        &[],
        &[
            ("env_exec", Ask),
            ("env_list", Auto),
            ("browser_click", Ask),
            ("browser_link", Ask),
            (buy, Ask),
            (items, Auto),
        ],
    )
    .await;
    check(
        Mode::Auto,
        &wildcard,
        &[
            ("env_exec", Deny),
            ("env_list", Auto),
            ("browser_click", Ask),
            ("browser_share", Auto),
            ("time_now", Ask),
            (buy, Ask),
        ],
    )
    .await;
    // A remembered read outlives a wildcard Ask, as it does when the tool runs.
    check(Mode::Auto, &services, &[(buy, Auto), (items, Auto), ("env_service:*", Deny)]).await;
    check(Mode::Auto, &services[..2], &[(buy, Ask), (items, Ask), ("time_now", Deny)]).await;
    check(
        Mode::Auto,
        &nested,
        &[("subagent_send", Ask), ("file_edit", Deny), ("capsule_save", Deny), ("env_service:*", Ask)],
    )
    .await;

    // An agent profile's limits are not the global setting.
    f.save(Mode::Auto, &[]).await;
    let mut profiles = f.app.store.agent_profiles().await.unwrap();
    profiles.agents[0].permissions.insert("env_exec".into(), Deny);
    f.app.store.set_agent_profiles(profiles).await.unwrap();
    assert_eq!(f.list().await["env_exec"].global, Auto);
}

#[tokio::test]
async fn endpoint_requires_a_session_and_returns_the_contract() {
    let f = Fixture::new().await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}/api", listener.local_addr().unwrap());
    let router = crate::api::router(f.root.clone());
    tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    let http = reqwest::Client::new();
    let url = format!("{base}/settings/policy/tools");
    assert_eq!(http.get(&url).send().await.unwrap().status(), 401);
    let setup = json!({"email":"admin@example.org","setup_code":CODE,"password":"test password","device_name":"test"});
    let session: Value =
        http.post(format!("{base}/setup")).json(&setup).send().await.unwrap().json().await.unwrap();
    let response = http.get(&url).bearer_auth(session["token"].as_str().unwrap()).send().await.unwrap();
    assert_eq!(response.status(), 200);
    let tools: Vec<Value> = response.json().await.unwrap();
    let tabs = tools.iter().find(|t| t["key"] == "browser_tabs").unwrap();
    assert_eq!(tabs["group"], "browser_*");
    assert_eq!(tabs["read_only"], true);
    assert!(tabs["description"].is_string());
    assert!(matches!(tabs["global"].as_str(), Some("auto" | "ask" | "deny")));
    assert_eq!(tabs.as_object().unwrap().len(), 5);
}

#[test]
fn capsule_discovery_requires_a_shared_exception() {
    use Decision::*;
    let mut p = Policy { mode: Mode::Deny, ..Default::default() };
    assert_eq!(capsule_visible(&p, "capsule_delete"), Some(false));
    p.rules.insert("capsule:delete:demo".into(), Auto);
    p.rules.insert("capsule:run:demo".into(), Ask);
    assert_eq!(capsule_visible(&p, "capsule_delete"), Some(true));
    assert_eq!(capsule_visible(&p, "capsule__demo__lookup"), Some(true));
    assert_eq!(capsule_visible(&p, "capsule__other__lookup"), Some(false));
    crate::policy::delegate(
        &mut p,
        &[("capsule:delete".into(), Deny), ("capsule:delete:other".into(), Auto)].into(),
    );
    assert_eq!(capsule_visible(&p, "capsule_delete"), Some(false));
    p.rules.insert("capsule:create".into(), Ask);
    assert_eq!(capsule_visible(&p, "capsule_save"), Some(true));
}
