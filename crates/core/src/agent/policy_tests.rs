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
