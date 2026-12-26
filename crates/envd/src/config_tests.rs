use super::*;
use crate::mcp::tests::MOCK;
use serde_json::json;
use unum_proto::envd::LocalServerState;

fn server() -> Value {
    json!({"command":"python3","args":["-c",MOCK],"env":{"FROM_HOME":"${env:HOME}","LITERAL":"hello $world"}})
}

fn set(entries: Value) -> LocalMcpUpdate {
    LocalMcpUpdate { set: entries.as_object().unwrap().clone(), ..Default::default() }
}

fn state(c: &LocalMcpConfig, name: &str) -> LocalServerState {
    c.status.iter().find(|s| s.name == name).unwrap().state
}

#[tokio::test]
async fn stdin_settings_are_read_only() {
    let local = Local::open(&json!({"mcpServers":{}}).to_string(), None, None, true).await.unwrap();
    assert!(!local.config().writable);
    let err = local.update(set(json!({"a": server()}))).await.unwrap_err();
    assert!(format!("{err}").contains("standard input"));
}

#[tokio::test]
async fn a_byte_order_mark_is_ignored() {
    let doc = format!("\u{feff}{}", json!({"mcpServers":{"off":{"command":"x","enabled":false}}}));
    let local = Local::open(&doc, None, None, true).await.unwrap();
    assert_eq!(local.config().servers.len(), 1);
}

#[tokio::test]
async fn update_tests_saves_and_reloads() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("nested").join("mcp.json");
    let local = Local::open("", Some(path.clone()), None, true).await.unwrap();
    assert!(local.config().servers.is_empty());

    // A failing new server is rejected and nothing is written.
    let err = local.update(set(json!({"broken": {"command": "/nonexistent/mcp"}}))).await.unwrap_err();
    assert!(format!("{err}").contains("broken: Command or folder not found"), "{err}");
    assert!(!path.exists());
    // Unknown keys and WSL-only restrictions fail before anything starts.
    assert!(local.update(set(json!({"x": {"command": "a", "shell": true}}))).await.is_err());

    let saved = local.update(set(json!({"ok": server()}))).await.unwrap();
    assert_eq!(state(&saved, "ok"), LocalServerState::Ready);
    assert_eq!(local.tools().len(), 1);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    }
    let first = local.manager().entries["ok"].clone();

    // Unrelated changes keep the running session of an unchanged server.
    let mut broken = set(json!({"broken": {"command": "/nonexistent/mcp"}}));
    broken.allow_errors = true;
    let c = local.update(broken).await.unwrap();
    assert_eq!(state(&c, "broken"), LocalServerState::Error);
    assert!(Arc::ptr_eq(&first, &local.manager().entries["ok"]));
    // Turning a server off removes its tools from the catalog.
    let mut off = server();
    off["enabled"] = json!(false);
    let c = local.update(set(json!({"ok": off}))).await.unwrap();
    assert_eq!(state(&c, "ok"), LocalServerState::Off);
    assert!(local.tools().is_empty());
    let c = local
        .update(LocalMcpUpdate { remove: vec!["broken".into()], ..set(json!({"ok": server()})) })
        .await
        .unwrap();
    assert_eq!(c.servers.len(), 1);
    local.manager().disconnect().await;

    // A restart trusts the cache without starting anything.
    let text = std::fs::read_to_string(&path).unwrap();
    let reopened = Local::open(&text, Some(path.clone()), None, true).await.unwrap();
    assert_eq!(reopened.tools().len(), 1);
    assert!(reopened.manager().entries["ok"].client.lock().await.is_none());
    // A hand edit invalidates that server's cached tools.
    let mut doc: Value = serde_json::from_str(&text).unwrap();
    doc["mcpServers"]["ok"]["command"] = json!("/nonexistent/mcp");
    let edited = Local::open(&doc.to_string(), Some(path), None, true).await.unwrap();
    assert_eq!(state(&edited.config(), "ok"), LocalServerState::Error);
    assert!(edited.tools().is_empty());
}

#[tokio::test]
async fn servers_that_are_off_can_be_checked_but_are_never_offered() {
    let dir = tempfile::tempdir().unwrap();
    let local = Local::open("", Some(dir.path().join("mcp.json")), None, true).await.unwrap();
    let info = |c: &LocalMcpConfig| c.status.iter().find(|s| s.name == "s").unwrap().clone();
    let idle = |local: &Local| local.tools().is_empty() && local.manager().entries.is_empty();
    let off = |mut raw: Value| {
        raw["enabled"] = json!(false);
        set(json!({"s": raw}))
    };
    let refresh = || LocalMcpUpdate { refresh: vec!["s".into()], ..Default::default() };

    // A changed connection is tested before it is saved, on or off.
    let broken = json!({"command": "/nonexistent/mcp"});
    let err = local.update(off(broken.clone())).await.unwrap_err();
    assert!(format!("{err}").contains("s: Command or folder not found"), "{err}");
    assert!(local.config().servers.is_empty());
    let s = info(&local.update(off(server())).await.unwrap());
    assert_eq!((s.state, s.tools, s.error), (LocalServerState::Off, 1, None));
    assert_eq!(s.tool_names.unwrap().len(), 1);
    assert!(idle(&local));

    // Turning it off keeps the known tools for settings without another start.
    local.update(set(json!({"s": server()}))).await.unwrap();
    assert_eq!(local.tools().len(), 1);
    let s = info(&local.update(off(server())).await.unwrap());
    assert_eq!((s.state, s.tools), (LocalServerState::Off, 1));
    assert!(idle(&local));

    // Checking on request reports success and failure and leaves it off.
    let s = info(&local.update(refresh()).await.unwrap());
    assert!(s.state == LocalServerState::Off && s.tool_names.is_some() && s.error.is_none());
    let mut anyway = off(broken);
    anyway.allow_errors = true;
    local.update(anyway).await.unwrap();
    let s = info(&local.update(refresh()).await.unwrap());
    assert!(s.state == LocalServerState::Off && s.tool_names.is_none());
    assert_eq!(s.error.as_deref(), Some("Command or folder not found"));
    assert!(idle(&local));
}

#[tokio::test]
async fn refresh_reports_failures_without_rejecting() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("mcp.json");
    let doc = json!({"mcpServers": {"gone": {"command": "/nonexistent/mcp"}}, "cachedTools": [{"server":"gone","name":"t","schema":{}}]});
    let local = Local::open(&doc.to_string(), Some(path), None, true).await.unwrap();
    assert_eq!(state(&local.config(), "gone"), LocalServerState::Ready);
    let c =
        local.update(LocalMcpUpdate { refresh: vec!["gone".into()], ..Default::default() }).await.unwrap();
    assert_eq!(state(&c, "gone"), LocalServerState::Error);
    assert!(local.tools().is_empty());
}
