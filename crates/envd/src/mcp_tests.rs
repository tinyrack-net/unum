use super::*;
use serde_json::json;

pub(crate) const MOCK: &str = r#"
import json, os, sys
assert os.environ['FROM_HOME'] == os.environ['HOME']
assert os.environ['LITERAL'] == 'hello $world'
for line in sys.stdin:
    req = json.loads(line)
    if 'id' not in req: continue
    if req['method'] == 'initialize':
        result = dict(protocolVersion='2025-11-25', capabilities={'tools':{}}, serverInfo=dict(name='test',version='1'))
    elif req['method'] == 'tools/list':
        result = dict(tools=[dict(name='echo',inputSchema=dict(type='object'))])
    else:
        result = dict(content=[dict(type='text',text=req['params']['arguments']['text'] + str(os.getpid()))])
    print(json.dumps(dict(jsonrpc='2.0', id=req['id'],result=result)),flush=True)
"#;

fn servers(v: Value) -> BTreeMap<String, Value> {
    serde_json::from_value(v).unwrap()
}

#[test]
fn internal_environment_is_not_addressable() {
    for value in ["${env:ENVD_TOKEN}", "${env:envd_token}", "${env:BAD;cmd}", "${env:}"] {
        assert!(reference(value).is_err());
    }
}

#[tokio::test]
async fn discovery_cached_start_and_reuse() {
    let config = servers(
        json!({"test":{"command":"python3","env":{"FROM_HOME":"${env:HOME}","LITERAL":"hello $world"},"args":["-c",MOCK]},"off":{"enabled":false}}),
    );
    let probe = Manager::build(config.clone(), None, |_, _| None).await.unwrap();
    assert_eq!(probe.tools.len(), 1);
    probe.disconnect().await;
    let cached = probe.tools.clone();
    let m = Manager::build(config, Some(Uuid::nil()), |_, _| Some(Ok(cached.clone()))).await.unwrap();
    assert!(m.entries["test"].client.lock().await.is_none());
    assert!(m.invoke("test", "other", json!({})).await.is_err());
    assert!(m.invoke("test", "echo", json!([])).await.is_err());
    let first = m.invoke("test", "echo", json!({"text":"hello"})).await.unwrap();
    assert!(first["content"][0]["text"].as_str().unwrap().starts_with("hello"));
    assert_eq!(first, m.invoke("test", "echo", json!({"text":"hello"})).await.unwrap());
    m.entries["test"].client.lock().await.as_ref().unwrap().service().stale.store(true, Ordering::Release);
    assert_ne!(first, m.invoke("test", "echo", json!({"text":"hello"})).await.unwrap());
    m.disconnect().await;
    assert!(m.entries["test"].client.lock().await.is_none());
}

#[tokio::test]
async fn one_failed_server_does_not_hide_the_others() {
    let config = servers(
        json!({"invalid":{"args":42},"broken":{"command":"/nonexistent/mcp"},"ok":{"command":"python3","args":["-c",MOCK],"env":{"FROM_HOME":"${env:HOME}","LITERAL":"hello $world"}}}),
    );
    let m = Manager::build(config, None, |_, _| None).await.unwrap();
    assert_eq!(m.failed, 2);
    assert_eq!(m.tools[0].server, "ok");
    assert_eq!(m.errors["broken"], "Command or folder not found");
    assert!(m.errors["invalid"].starts_with("Invalid settings"));
    m.disconnect().await;
}
