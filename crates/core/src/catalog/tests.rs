use super::*;
use unum_proto::mcp::McpAccess;

fn empty_mcp() -> McpTurn {
    McpTurn {
        access: McpAccess::Use,
        local: Default::default(),
        routes: Default::default(),
        specs: vec![],
        read_only: Default::default(),
    }
}
fn catalog(specs: Vec<ToolSpec>) -> (Catalog, Vec<ToolSpec>) {
    Catalog::build(specs, &empty_mcp())
}
fn search(c: &Catalog, v: Value) -> Value {
    serde_json::from_str(&c.search(&v).unwrap()).unwrap()
}
#[test]
fn environment_tools_are_direct_and_limited_to_list_and_exec() {
    let (catalog, exposed) = catalog(crate::tools::specs());
    assert!(catalog.entries.is_empty());
    let names: Vec<_> = exposed.iter().map(|s| s.function.name.as_str()).collect();
    assert_eq!(names, ["env_exec", "env_list", "tool_execute", "tool_search"]);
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
fn capsules_expose_only_source_management_and_isolated_previews() {
    let (c, exposed) = catalog(crate::runtime::specs());
    assert_eq!(search(&c, json!({"namespace":"capsule"}))["total"], 12);
    assert_eq!(search(&c, json!({"query":"캡슐"}))["matches"][0]["namespace"], "capsule");
    let resolve = |name: &str, args: &Value| {
        c.resolve(&exposed, "tool_execute", &json!({"name":name,"arguments":args}).to_string())
    };
    // Runtime management tools are excluded from nested tools.call declarations.
    for name in ["capsule_list", "capsule_read", "capsule_save", "capsule_preview", "capsule_capture"] {
        assert!(crate::runtime::is_tool(name));
    }
    assert!(resolve("capsule_delete", &json!({"capsule":"todo","revision":1})).is_ok());
    assert!(resolve("capsule_delete", &json!({"capsule":"todo","revision":1,"generation":0})).is_err());
    assert!(resolve("capsule_delete", &json!({"capsule":"todo"})).is_err());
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

// Built-ins plus unrelated services with overlapping names, verbs and descriptions.
fn discovery_fixture() -> Catalog {
    let mut tools = crate::runtime::specs();
    tools.extend(crate::browser::specs());
    tools.extend(crate::tools::specs());
    for (name, desc) in [
        ("schedule_list", "List all scheduled tasks, global and project."),
        ("schedule_history", "Read recent task results."),
        ("schedule_create", "Create a scheduled task."),
        ("notes_search", "Find notes across all projects and global notes."),
        ("notes_read", "Read one note and its revision."),
        (
            "notes_write",
            "Create a note in this chat's project by default. Replace any note with id and revision.",
        ),
        ("chats_search", "Search past conversations."),
        ("chats_read", "Read earlier chat messages."),
        ("file_copy", "Copy a file from this chat into an environment."),
        ("capsule__parcel__estimate", "Estimate shipping cost for a package by weight in grams."),
        ("capsule__tax__vat", "Calculate VAT on a price."),
        ("capsule__fx__convert", "Convert currencies at today's exchange rate."),
        ("mcp__warehouse__lookupStock", "Look up available inventory by SKU."),
        ("mcp__desk__shipment", "Track a delivery by tracking number."),
        ("mcp__mail__listMessages", "List recent email messages."),
        ("mcp__mail__searchMessages", "Search email by sender or subject."),
        ("mcp__calendar__listEvents", "List calendar events."),
        ("mcp__notebook__list", "List notebooks."),
    ] {
        tools.push(spec(name, desc, json!({"type":"object"})));
    }
    catalog(tools).0
}

#[test]
fn capability_ranking() {
    let c = discovery_fixture();
    let queries = [
        ("scheduled tasks list", "schedule_list"),
        ("예약 작업 목록", "schedule_list"),
        ("예약 작업 스케줄", "schedule_list"),
        ("scheduler.schedule_list", "schedule_list"),
        ("예약 실행 기록", "schedule_history"),
        ("schedule history", "schedule_history"),
        ("예약 생성", "schedule_create"),
        ("save a note", "notes_write"),
        ("메모 저장", "notes_write"),
        ("메모를 찾아줘", "notes_search"),
        ("노트 읽기", "notes_read"),
        ("past chat search", "chats_search"),
        ("대화 기록 검색", "chats_search"),
        ("capsule save", "capsule_save"),
        ("캡슐 목록", "capsule_list"),
        ("캡슐 미리보기", "capsule_preview"),
        ("capsule.parcel__estimate", "capsule__parcel__estimate"),
        ("배송비 계산기", "capsule__parcel__estimate"),
        ("shipping cost calculator", "capsule__parcel__estimate"),
        ("환율 변환", "capsule__fx__convert"),
        ("exchange rate capsule", "capsule__fx__convert"),
        ("브라우저 클릭", "browser_click"),
        ("browser DOM", "browser_snapshot"),
        ("브라우저 대화상자", "browser_dialog"),
        ("브라우저 차단요소", "browser_blockers"),
        ("브라우저 해결", "browser_resolve"),
        ("browser select option", "browser_select"),
        ("browser wait text", "browser_wait"),
        ("브라우저 스크린샷", "browser_screenshot"),
        ("file copy", "file_copy"),
        ("warehouse stock", "mcp__warehouse__lookupStock"),
        ("재고 조회", "mcp__warehouse__lookupStock"),
        ("배송 추적", "mcp__desk__shipment"),
        ("메일 검색", "mcp__mail__searchMessages"),
        ("email messages list", "mcp__mail__listMessages"),
        ("calendar events", "mcp__calendar__listEvents"),
    ];
    let paraphrases = [
        ("list scheduled jobs", "schedule_list"),
        ("scheduled tasks list reservations cron", "schedule_list"),
        ("브라우저에서 페이지 열기", "browser_open"),
        ("파일을 복사해줘", "file_copy"),
        ("past conversations", "chats_search"),
        ("find personal memo", "notes_search"),
        ("캡슐에 저장", "capsule_save"),
        ("노트에 기록해줘", "notes_write"),
        ("메모 조회", "notes_read"),
        ("メール 検索", "mcp__mail__searchMessages"),
        ("예약 작업 실행 이력", "schedule_history"),
        ("current exchange rate", "capsule__fx__convert"),
        ("stock inventory quantity lookup", "mcp__warehouse__lookupStock"),
        ("parcel shipping price quote", "capsule__parcel__estimate"),
        ("read browser page structure", "browser_snapshot"),
        ("browser screenshot image", "browser_screenshot"),
        ("lookupStock", "mcp__warehouse__lookupStock"),
        ("자바스크립트 실행", "runtime_run"),
        ("list saved capsules", "capsule_list"),
    ];
    let mut misses = vec![];
    for (q, target) in queries.into_iter().chain(paraphrases) {
        let r = search(&c, json!({"query":q,"detail":"summary"}));
        let pos = r["matches"].as_array().unwrap().iter().position(|m| m["name"] == target);
        if pos != Some(0) {
            misses.push((q, target, r["matches"][0]["name"].clone(), pos));
        }
    }
    assert!(misses.is_empty(), "{misses:?}");
}

#[test]
fn exact_filters_do_not_expand_and_hints_stay_scoped() {
    let c = discovery_fixture();
    let wrong = "scheduler.schedule_list";
    let result = search(&c, json!({"names":[wrong]}));
    assert_eq!(result["total"], 0);
    assert_eq!(result["suggestions"], json!(["schedule_list"]));
    assert!(c.resolve(&[], wrong, "{}").is_err());
    let scoped = search(&c, json!({"names":[wrong],"namespace":"notes"}));
    assert_eq!(scoped["total"], 0);
    assert!(scoped.get("suggestions").is_none());
    assert_eq!(
        search(&c, json!({"names":["capsule.parcel__estimate"]}))["suggestions"],
        json!(["capsule__parcel__estimate"])
    );
    assert_eq!(search(&c, json!({"query":"co"}))["total"], 0);
    assert_eq!(search(&c, json!({"query":"schedule_list"}))["matches"][0]["name"], "schedule_list");
    let page = |q: &str, cursor: usize| search(&c, json!({"query":q,"cursor":cursor,"limit":1}));
    let first = page("schedule", 0);
    assert_eq!(first, page("schedule schedule", 0));
    assert_ne!(first["matches"], page("schedule", 1)["matches"]);
}

#[test]
fn default_deny_routes_only_visible_targets_and_honors_overrides() {
    use Decision::*;
    let mut tools = crate::tools::specs();
    tools.extend(crate::runtime::specs());
    tools.extend(crate::browser::specs());
    tools.push(crate::subagents::spec());
    let prepare = |p: &Policy| Catalog::for_agent(tools.clone(), &empty_mcp(), p);
    let names = |specs: &[ToolSpec]| specs.iter().map(|s| s.function.name.clone()).collect::<Vec<_>>();
    let mut blocked = Policy { mode: policy::Mode::Deny, ..Default::default() };
    let (catalog, exposed) = prepare(&blocked);
    assert!(catalog.entries.is_empty() && exposed.is_empty());
    policy::apply_agent(&mut blocked, &BTreeMap::from([("capsule_list".into(), Auto)]));
    let (catalog, exposed) = prepare(&blocked);
    assert_eq!(names(&exposed), ["tool_execute", "tool_search"]);
    assert!(catalog.contains("capsule_list") && !catalog.contains("capsule_read"));
    blocked.rules.insert("tool_execute".into(), Deny);
    assert_eq!(names(&prepare(&blocked).1), ["tool_search"]);
    let mut p = Policy::default();
    p.rules.insert("*".into(), Deny);
    let (c, exposed) = prepare(&p);
    assert!(exposed.is_empty() && c.entries.is_empty());
    p.rules.insert("env_list".into(), Auto);
    let (c, exposed) = prepare(&p);
    assert_eq!(names(&exposed), ["env_list"]);
    assert!(c.resolve(&exposed, "env_list", "{}").is_ok());
    assert!(c.resolve(&exposed, "tool_search", "{}").is_err());
    p.rules.insert("capsule_list".into(), Ask);
    let (c, exposed) = prepare(&p);
    assert_eq!(names(&exposed), ["env_list", "tool_execute", "tool_search"]);
    assert_eq!(search(&c, json!({}))["namespaces"][0]["tool_count"], 1);
    assert_eq!(search(&c, json!({"names":["capsule_list","capsule_read"]}))["total"], 1);
    let wrap = |name: &str| json!({"name":name,"arguments":{}}).to_string();
    assert!(c.resolve(&exposed, "tool_execute", &wrap("capsule_list")).is_ok());
    for denied in ["capsule_read", "env_exec", "runtime_run", "subagent_run"] {
        assert!(!c.contains(denied));
        assert!(c.resolve(&exposed, denied, "{}").is_err());
        assert!(c.resolve(&exposed, "tool_execute", &wrap(denied)).is_err());
    }
    for wrapper in ["tool_search", "tool_execute"] {
        assert_eq!(policy::decide(&p, wrapper, None, false, &Value::Null), Auto);
    }
    p.rules.insert("tool_execute".into(), Deny);
    policy::apply_agent(&mut p, &BTreeMap::from([("tool_search".into(), Deny)]));
    assert_eq!(names(&prepare(&p).1), ["env_list"]);
    for wrapper in ["tool_search", "tool_execute"] {
        assert_eq!(policy::decide(&p, wrapper, None, false, &Value::Null), Deny);
    }
    policy::apply_agent(&mut p, &BTreeMap::from([("capsule_*".into(), Deny), ("env_list".into(), Deny)]));
    let (c, exposed) = prepare(&p);
    assert!(exposed.is_empty() && c.entries.is_empty());
}

#[test]
fn hidden_prerequisites_and_partial_browser_prompt() {
    let mut p = Policy::default();
    p.rules.insert("*".into(), Decision::Deny);
    let capsule = "capsule__example__read";
    for name in [capsule, "capsule_capture", "browser_click"] {
        p.rules.insert(name.into(), Decision::Auto);
    }
    let mut tools = crate::runtime::specs();
    tools.extend(crate::browser::specs());
    tools.push(spec(capsule, "read", json!({})));
    let (c, _) = Catalog::for_agent(tools, &empty_mcp(), &p);
    assert!(!c.contains(capsule) && !c.contains("capsule_capture"));
    let prompt = crate::prompts::default_for(c.names());
    assert!(prompt.contains("browser_click"));
    assert!(!prompt.contains("browser_snapshot") && !prompt.contains("browser_type"));
}

#[test]
fn delegated_catalog_intersects_parent_and_worker_exceptions() {
    use Decision::*;
    let mut p = Policy::default();
    policy::apply_agent(&mut p, &BTreeMap::from([("*".into(), Deny), ("capsule_list".into(), Auto)]));
    let mut child = p.clone();
    policy::delegate(&mut child, &BTreeMap::from([("capsule_read".into(), Auto)]));
    let (catalog, specs) = Catalog::for_agent(crate::runtime::specs(), &empty_mcp(), &child);
    assert_eq!(catalog.entries.len(), 1);
    assert!(catalog.contains("capsule_list"));
    assert!(catalog.resolve(&specs, "tool_search", "{}").is_ok());
    assert!(catalog.resolve(&specs, "tool_execute", r#"{"name":"capsule_list","arguments":{}}"#).is_ok());
    policy::delegate(&mut p, &BTreeMap::from([("capsule_list".into(), Deny)]));
    let (catalog, specs) = Catalog::for_agent(crate::runtime::specs(), &empty_mcp(), &p);
    assert!(catalog.entries.is_empty() && specs.is_empty());
}

#[test]
fn browser_aliases_use_active_rules_for_discovery_and_resolution() {
    use Decision::*;
    let mut p = Policy::default();
    p.rules.insert("browser_click".into(), Deny);
    p.rules.insert("browser_snapshot".into(), Deny);
    policy::apply_agent(&mut p, &[("browser_click".into(), Auto), ("browser_dialog".into(), Deny)].into());
    let (catalog, specs) = Catalog::for_agent(crate::browser::specs(), &empty_mcp(), &p);
    for (name, allowed) in [("browser_select", true), ("browser_dialog", false), ("browser_wait", false)] {
        let args = json!({"name":name,"arguments":{"ref":1,"profile":"test","value":"item"}}).to_string();
        assert_eq!(catalog.contains(name), allowed);
        assert_eq!(catalog.resolve(&specs, "tool_execute", &args).is_ok(), allowed);
    }
}
