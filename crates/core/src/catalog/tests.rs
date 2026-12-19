use super::*;
use unum_proto::mcp::McpAccess;

fn catalog(specs: Vec<ToolSpec>) -> (Catalog, Vec<ToolSpec>) {
    Catalog::build(
        specs,
        &McpTurn {
            access: McpAccess::Use,
            local: Default::default(),
            routes: Default::default(),
            specs: vec![],
            read_only: Default::default(),
        },
    )
}
fn search(c: &Catalog, v: Value) -> Value {
    serde_json::from_str(&c.search(&v).unwrap()).unwrap()
}
#[test]
fn core_is_constant_and_discovery_is_paged() {
    let mut tools = crate::tools::specs();
    let (small, core) = catalog(tools.clone());
    for i in 0..1000 {
        let mut s = spec("placeholder", "unique description", json!({"type":"object"}));
        s.function.name = format!("capsule__sample{i}__lookup");
        tools.push(s);
    }
    let (large, exposed) = catalog(tools);
    assert_eq!(json!(core), json!(exposed));
    assert!(!small.index().contains("sample"));
    assert!(large.index().len() < 3200);
    let first = search(&large, json!({}));
    assert_eq!(first["next_cursor"], 30);
    let second = search(&large, json!({"cursor":30}));
    assert_ne!(first["namespaces"][0], second["namespaces"][0]);
    let response = search(&large, json!({"query":"lookup"}));
    assert_eq!(response["total"], 1000);
    assert!(response["matches"][0]["input_schema"].is_object());
    assert!(response["matches"][3]["input_schema"].is_null());
    assert_eq!(search(&large, json!({"namespace":"capsule.sample99"}))["total"], 1);
}
#[test]
fn exact_execution_is_stateless_and_cannot_escape_the_snapshot() {
    let (c, exposed) = catalog(crate::runtime::specs());
    let run = |name: &str, args: Value| {
        c.resolve(&exposed, "tool_execute", &json!({"name":name,"arguments":args}).to_string())
    };
    assert_eq!(run("capsule_info", json!({"capsule":"a"})).unwrap().0, "capsule_info");
    assert!(run("capsule_info", json!({})).unwrap_err().to_string().contains("input_schema"));
    for n in ["tool_search", "tool_execute", "subagent_run", "file_send", "capsule__missing__lookup"] {
        assert!(run(n, json!({})).is_err());
    }
    assert!(c.resolve(&exposed, "capsule_info", "not-json").is_err());
    assert_eq!(search(&c, json!({"names":["capsule_info","file_send"]}))["total"], 1);
    assert_eq!(search(&c, json!({"query":"캡슐"}))["matches"][0]["namespace"], "capsule");
    assert_eq!(search(&c, json!({"query":"カプセル"}))["matches"][0]["namespace"], "capsule");
    assert!(search(&c, json!({"query":"nonesuch"}))["hint"].is_string());
    assert!(c.search(&json!({"limit":0})).is_err());
}
#[test]
fn project_runs_saved_programs_only() {
    let (c, exposed) = catalog(crate::runtime::agent_specs(true));
    for name in ["dry_run", "runtime_run"] {
        assert!(c.resolve(&exposed, name, r#"{"capsule":"atlas","tool":"lookup"}"#).is_ok());
        assert!(c.resolve(&exposed, name, r#"{"code":"return 1"}"#).is_err());
        assert!(c.resolve(&exposed, name, r#"{"capsule":"atlas","code":"return 1"}"#).is_err());
    }
    assert!(!c.contains("fetch"));
}

#[test]
fn oversized_schema_is_not_silently_truncated() {
    let schema = json!({"type":"object","description":"a".repeat(13000)});
    let (c, _) = catalog(vec![spec("notes_read", "Read", schema.clone())]);
    let row = search(&c, json!({"query":"read"}));
    assert!(row["matches"][0]["hint"].is_string());
    assert_eq!(search(&c, json!({"names":["notes_read"]}))["matches"][0]["input_schema"], schema);
}
