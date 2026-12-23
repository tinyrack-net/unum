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
    assert_eq!(search(&small, json!({"namespace":"capsule.sample99"}))["total"], 0);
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
    assert!(
        c.search(&json!({"name":"tool_search","arguments":{}})).unwrap_err().to_string().contains("directly")
    );
}
#[test]
fn oversized_schema_is_not_silently_truncated() {
    let schema = json!({"type":"object","description":"a".repeat(13000)});
    let (c, _) = catalog(vec![spec("notes_read", "Read", schema.clone())]);
    let row = search(&c, json!({"query":"read"}));
    assert!(row["matches"][0]["hint"].is_string());
    assert_eq!(search(&c, json!({"names":["notes_read"]}))["matches"][0]["input_schema"], schema);
}

#[test]
fn pods_expose_only_source_management_and_isolated_previews() {
    let (c, exposed) = catalog(crate::runtime::specs());
    assert_eq!(search(&c, json!({"namespace":"capsule"}))["total"], 11);
    assert_eq!(search(&c, json!({"query":"캡슐"}))["matches"][0]["namespace"], "capsule");
    let resolve = |name: &str, args: &Value| {
        c.resolve(&exposed, "tool_execute", &json!({"name":name,"arguments":args}).to_string())
    };
    // Runtime management tools are excluded from nested tools.call declarations.
    for name in ["capsule_list", "capsule_read", "capsule_save", "capsule_preview", "capsule_capture"] {
        assert!(crate::runtime::is_tool(name));
    }
    assert!(resolve("capsule_preview", &json!({"code":"a","steps":[{"capsule":"1"}]})).is_ok());
    assert!(resolve("capsule_preview", &json!({})).is_err());
    let files = json!({"server.js":"test","public/index.html":"view"});
    let requests = json!([{"method":"GET","path":"/"}]);
    assert!(resolve("capsule_preview", &json!({"files":files,"requests":requests})).is_ok());
    assert!(resolve("capsule_preview", &json!({"files":files,"code":"legacy"})).is_err());
    assert!(resolve("capsule_preview", &json!({"files":files,"steps":[],"requests":requests})).is_err());
    for key in ["id", "storage", "pod_db", "capsule_names"] {
        assert!(resolve("capsule_preview", &json!({"code":"a", (key):"private"})).is_err());
    }
    assert!(
        resolve(
            "capsule_capture",
            &json!({"capsule":"todo","revision":2,"viewports":["mobile","tablet","desktop"]})
        )
        .is_ok()
    );
    for invalid in [
        json!({"capsule":"todo","revision":2,"capture_device":"spoof"}),
        json!({"capsule":"todo"}),
        json!({"files":files,"changes":{"a.js":""}}),
        json!({"files":files,"viewports":["mobile","mobile"]}),
        json!({"files":files,"internet":true}),
    ] {
        assert!(resolve("capsule_capture", &invalid).is_err());
    }
    assert!(resolve("capsule_list", &json!({})).is_ok());
    assert!(resolve("capsule_read", &json!({"capsule":"todo"})).is_ok());
    assert!(resolve("capsule_read", &json!({"capsule":"todo","storage":true})).is_err());
    let patch = json!({"capsule":"todo","revision":2,"edits":[{"path":"public/app.js","oldText":"foo","newText":"bar"}]});
    for tool in ["capsule_capture", "capsule_save"] {
        assert!(resolve(tool, &patch).is_ok());
        let mut described = patch.clone();
        described["summary"] = json!("장바구니 수정");
        assert!(resolve(tool, &described).is_ok());
        described["review"] = json!({"after":{}});
        assert!(resolve(tool, &described).is_err());
        described.as_object_mut().unwrap().remove("review");
        described["summary"] = json!("x".repeat(161));
        assert!(resolve(tool, &described).is_err());
        for (k, v) in [("revision", json!(0)), ("changes", json!({"file.js":"x"})), ("edits", json!([]))] {
            let mut bad = patch.clone();
            bad[k] = v;
            assert!(resolve(tool, &bad).is_err());
        }
    }
    for action in [
        json!({"click":"#a","fill":"#b","value":"x"}),
        json!({"eval":"foo"}),
        json!({"fill":"#x"}),
        json!({"click":""}),
        json!({"click":"#a","value":"x"}),
    ] {
        assert!(resolve("capsule_capture", &json!({"files":files,"actions":[action]})).is_err());
    }
    let mut patch =
        json!({"capsule":"todo","revision":2,"title":"Title","changes":{"lib/x.js":"x","old.js":null}});
    assert!(resolve("capsule_save", &patch).is_ok());
    patch["revision"] = json!(0);
    assert!(resolve("capsule_save", &patch).is_err());
    patch["revision"] = json!(1);
    patch["files"] = files;
    assert!(resolve("capsule_save", &patch).is_err());
    let mut source = json!({"capsule":"todo","title":"Todo","code":"export default async () => '<p>Hi</p>'"});
    assert!(resolve("capsule_save", &source).is_err());
    source["revision"] = json!(-1);
    assert!(resolve("capsule_save", &source).is_err());
    for revision in [0, 7] {
        source["revision"] = json!(revision);
        assert_eq!(resolve("capsule_save", &source).unwrap().1, source);
    }
    for extra in ["storage", "grants", "calls"] {
        let mut invalid = source.clone();
        invalid[extra] = json!([]);
        assert!(resolve("capsule_save", &invalid).is_err());
    }
}

#[test]
fn hidden_execute_wrapper_cannot_be_called_by_guessing_its_name() {
    let (catalog, mut exposed) = catalog(crate::runtime::specs());
    exposed.retain(|s| s.function.name != "tool_execute");
    let args = json!({"name":"capsule_list","arguments":{}});
    assert!(catalog.resolve(&exposed, "tool_execute", &args.to_string()).is_err());
}
