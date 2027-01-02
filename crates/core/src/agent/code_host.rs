//! Parent-side bridge. A guest cannot choose its own grants, activity IDs or budget.
use super::*;
use crate::runtime::access;
use crate::runtime::callable;
use anyhow::ensure;
use unum_proto::capsules::CapsuleAccess;
use unum_proto::runtime::{CAPSULE_DEPTH, RuntimeFault};

/// The parent pins the complete effective access at entry. The leaf alone
/// grants tools; every ancestor must remain unchanged, including during Ask.
#[derive(Clone, Default)]
pub(crate) struct Principal {
    ids: Vec<String>,
    grants: Vec<CapsuleAccess>,
}

impl Principal {
    pub(super) fn id(&self) -> &str {
        self.ids.last().expect("installed capsule")
    }

    pub(super) fn direct_revision(&self) -> Option<i64> {
        match self.grants.as_slice() {
            [access] => Some(access.revision),
            _ => None,
        }
    }

    pub(super) async fn check(&self, app: &crate::UserScope) -> Result<()> {
        ensure!(app.is_active(), "inactive capsule owner");
        for (id, grant) in self.ids.iter().zip(&self.grants) {
            ensure!(&access::load(app, id).await? == grant, "Capsule access changed; restart the run");
        }
        Ok(())
    }

    pub(super) fn apply_policy(&self, p: &mut crate::policy::Policy) {
        if let Some(a) = self.grants.last() {
            *p = access::scoped_policy(p, a);
        }
    }
    pub(super) fn requires_approval(&self, name: &str) -> Result<bool> {
        ensure!(crate::host_features::capsule_callable(name), "not callable from capsule: {name}");
        match self.grants.last().and_then(|a| a.tools.get(name)).map(String::as_str) {
            Some("allow" | "inherit") => Ok(false),
            Some("ask") => Ok(true),
            _ => bail!("Capsule access does not allow {name}"),
        }
    }

    fn bind(&self, name: &str, args: &mut Value) -> Result<()> {
        self.requires_approval(name)?;
        let access = self.grants.last().context("missing capsule access")?;
        let resolve = |args: &mut Value,
                       key: &str,
                       bindings: &std::collections::BTreeMap<String, Option<String>>|
         -> Result<()> {
            let bound = args[key]
                .as_str()
                .filter(|s| !s.trim().is_empty())
                .and_then(|alias| bindings.get(alias))
                .and_then(Option::as_ref)
                .filter(|s| !s.trim().is_empty())
                .with_context(|| format!("A bound {key} alias is required"))?;
            args[key] = json!(bound);
            Ok(())
        };
        match name {
            "env_exec" | "file_copy" => resolve(args, "env", &access.environments)?,
            "file_send" => {
                for file in args["files"].as_array_mut().context("files must be an array")? {
                    if file.get("path").is_some() {
                        resolve(file, "env", &access.environments)?;
                    }
                }
            }
            n if crate::browser::is_browser_tool(n) => {
                resolve(args, "profile", &access.profiles)?;
                if n == "browser_fill_secret" {
                    let id = args["secret"]
                        .as_str()
                        .and_then(|alias| access.credentials.get(alias))
                        .filter(|c| c.kind == "login")
                        .and_then(|c| c.id)
                        .context("A bound login alias is required")?;
                    args["secret"] = json!(id);
                }
            }
            _ => {}
        }
        Ok(())
    }

    async fn turn<'a>(&'a self, original: &'a Turn<'a>) -> Result<Turn<'a>> {
        let mut turn = Turn { capsule: Some(self), policy: original.policy.clone(), ..*original };
        turn.policy = turn.current_policy().await?;
        Ok(turn)
    }
}

pub(crate) struct CodeHost<'a> {
    runner: &'a Runner<'a>,
    principal: Principal,
    pending_access: Option<CapsuleAccess>,
    code_catalog: std::sync::OnceLock<crate::catalog::Catalog>,
    /// Charged by the exchange loop, shared with nested capsules.
    pub(crate) budget: crate::runtime::Budget,
    pub(crate) tool_media: Vec<crate::llm::MediaPart>,
    pub(crate) pins: Option<std::collections::BTreeMap<String, String>>,
}

struct Activity<'a> {
    conv: &'a Conversation,
    id: Option<Uuid>,
}
impl Drop for Activity<'_> {
    fn drop(&mut self) {
        if let Some(id) = self.id {
            self.conv.finish_activity(id, None, false, CANCELLED.into());
        }
    }
}

// A cancelled or unattended host never hands its media to a run.
impl Drop for CodeHost<'_> {
    fn drop(&mut self) {
        crate::media::Previews::new(&self.runner.turn.server.attachments).track(&self.tool_media);
    }
}

impl<'a> CodeHost<'a> {
    pub(super) fn new(runner: &'a Runner<'a>) -> Self {
        Self {
            runner,
            code_catalog: Default::default(),
            tool_media: vec![],
            pins: None,
            principal: Principal::default(),
            pending_access: None,
            budget: crate::runtime::Budget::new(runner.turn.runtime.control.clone()),
        }
    }
    pub(crate) async fn check_stream_access(&self) -> Result<()> {
        let app = self.runner.turn.server;
        for (id, a) in self.principal.ids.iter().zip(&self.principal.grants) {
            access::check_stamp(&app.store.db, id, a.revision).await?;
        }
        Ok(())
    }
    pub(crate) fn capsule_stack(&self) -> &[String] {
        &self.principal.ids
    }
    pub(crate) fn remembers_tool(&self, name: &str) -> bool {
        self.principal.ids.len() == 1
            && self.pending_access.as_ref().is_some_and(|a| a.tools.get(name).is_some_and(|s| s == "allow"))
    }
    pub(crate) fn remember_tool(&mut self, name: &str) -> Result<()> {
        ensure!(self.principal.ids.len() == 1, "cannot persist nested approval");
        let a = &self.principal.grants[0];
        ensure!(a.tools.get(name).is_some_and(|s| s == "ask"), "invalid tool approval");
        self.pending_access.get_or_insert_with(|| a.clone()).tools.insert(name.into(), "allow".into());
        Ok(())
    }
    pub(crate) fn remembers_origin(&self, origin: &str) -> bool {
        self.principal.ids.len() == 1
            && self
                .pending_access
                .as_ref()
                .is_some_and(|a| a.network.get(origin).is_some_and(|s| s == "allow"))
    }
    pub(crate) fn remember_origin(&mut self, origin: &str) -> Result<()> {
        ensure!(self.principal.ids.len() == 1, "cannot persist nested approval");
        let a = &self.principal.grants[0];
        ensure!(
            a.network.get(origin).is_some_and(|s| matches!(s.as_str(), "ask" | "inherit")),
            "invalid origin approval"
        );
        self.pending_access.get_or_insert_with(|| a.clone()).network.insert(origin.into(), "allow".into());
        Ok(())
    }
    pub(crate) fn take_pending(&mut self) -> Option<CapsuleAccess> {
        self.pending_access.take()
    }
    pub(crate) async fn enter(&mut self, name: &str) -> Result<()> {
        ensure!(!self.principal.ids.iter().any(|s| s == name), "recursive capsule");
        if self.principal.ids.len() >= CAPSULE_DEPTH {
            return Err(RuntimeFault {
                code: "CAPSULE_DEPTH_LIMIT".into(),
                actual: Some(self.principal.ids.len() as u64 + 1),
                limit: Some(CAPSULE_DEPTH as u64),
                unit: Some("levels".into()),
            }
            .into());
        }
        let grant = access::load(self.runner.turn.server, name).await?;
        if self.principal.ids.is_empty() {
            self.pending_access = None;
        }
        self.principal.ids.push(name.to_owned());
        self.principal.grants.push(grant);
        Ok(())
    }
    pub(crate) fn has(&self, name: &str) -> bool {
        self.runner.capabilities.has(name)
    }
    pub(crate) fn bindings(&self, inline: bool) -> unum_proto::runtime::Bindings {
        let r = self.runner;
        if !inline {
            // Bindings expose the JS interface, never authority. The parent
            // enforces grants on each frame, independently of the model catalog.
            return unum_proto::runtime::Bindings {
                call: true,
                search: true,
                read: true,
                write: true,
                fetch: true,
                document: true,
            };
        }
        r.manifest.bindings(true)
    }
    pub(crate) async fn search(&mut self, query: &Value) -> Result<String> {
        let r = self.runner;
        if !self.principal.ids.is_empty() {
            let turn = self.principal.turn(r.turn).await?;
            let manifest = registry(&turn).await?;
            authorize(&turn, &manifest.mcp, "tool_search", query, r.worker).await?;
            return manifest
                .catalog
                .for_capsule(&manifest.specs, &manifest.mcp, |name| {
                    self.principal.requires_approval(name).is_ok()
                        && turn.refresh.is_none_or(|a| a.tool(name).is_ok())
                })
                .search(query);
        }
        ensure!(
            self.has("tool_search") && r.specs.iter().any(|s| s.function.name == "tool_search"),
            "tool_search unavailable"
        );
        authorize(r.turn, &r.mcp, "tool_search", query, r.worker).await?;
        self.code_catalog
            .get_or_init(|| r.catalog.filtered(|name| self.has(name) && callable(name)))
            .search(query)
    }
    pub(crate) fn validate(&self, calls: &[String]) -> Result<()> {
        for name in calls.iter().map(String::as_str) {
            ensure!(
                self.has(name)
                    && (self.runner.catalog.contains(name)
                        || self.runner.specs.iter().any(|s| s.function.name == name)),
                "TOOL_NOT_FOUND: unavailable or policy does not allow {name}"
            );
            ensure!(callable(name), "not callable from code: {name}");
        }
        Ok(())
    }
    pub(crate) async fn invoke(&mut self, name: &str, args: Value) -> Result<String> {
        let r = self.runner;
        if self.principal.ids.is_empty() {
            return Box::pin(self.invoke_as(r, name, args)).await;
        }
        let principal = self.principal.clone();
        let mut args = args;
        ensure!(args.is_object(), "expected tool arguments object");
        principal.bind(name, &mut args)?;
        let turn = principal.turn(r.turn).await?;
        let manifest = registry(&turn).await?;
        ensure!(
            manifest.capabilities.has(name),
            "TOOL_NOT_FOUND: unavailable or policy does not allow {name}"
        );
        let scoped = Runner { turn: &turn, manifest: &manifest, ..*r };
        Box::pin(self.invoke_as(&scoped, name, args)).await
    }
    async fn invoke_as(&mut self, r: &Runner<'_>, name: &str, args: Value) -> Result<String> {
        let raw = args.to_string();
        if let Some(approval) = r.turn.refresh {
            approval.tool(name)?;
        }
        let (_, mut args) = r.catalog.resolve(&r.specs, name, &raw)?;
        if let Some(project) = r.turn.project {
            crate::projects::apply_defaults(project, name, &mut args);
        }
        let id = Uuid::new_v4();
        let conv = r.turn.conv;
        conv.tool_started(id, name, &args);
        let mut activity = Activity { conv, id: Some(id) };
        if let Some(w) = r.worker {
            w.tool(name, &args);
        }
        let result = async {
            authorize_call(r.turn, &r.mcp, name, &args, r.worker, Some(self)).await?;
            Box::pin(self.dispatch_as(r, name, &args, true)).await
        }
        .await;
        let summary = match &result {
            Ok(_) => "OK".to_string(),
            Err(e) if e.is::<crate::runtime::UnknownWrite>() => {
                "The result of the external request is unknown.".into()
            }
            Err(e) => e
                .downcast_ref::<unum_proto::runtime::RuntimeFault>()
                .map_or_else(|| e.to_string(), |f| f.message().to_owned()),
        };
        if let Some(w) = r.worker {
            w.output(result.is_ok(), &summary);
        }
        conv.finish_activity(id, None, result.is_ok(), summary);
        activity.id = None;
        result
    }
    pub(super) async fn dispatch(&mut self, name: &str, args: &Value) -> Result<String> {
        Box::pin(self.dispatch_as(self.runner, name, args, false)).await
    }
    async fn dispatch_as(
        &mut self,
        r: &Runner<'_>,
        name: &str,
        args: &Value,
        from_code: bool,
    ) -> Result<String> {
        if name == "browser_dialog" {
            ensure!(self.principal.ids.is_empty() && r.worker.is_none(), "dialog requires interactive owner");
        }
        let visible;
        let turn = if let Some(w) = r.worker {
            w.recheck(r.turn, name, &r.mcp).await?;
            visible = Turn { conv: w.parent, policy: r.turn.policy.clone(), ..*r.turn };
            &visible
        } else {
            r.turn
        };
        if turn.capsule.is_some() {
            ensure!(turn.current_policy().await? == turn.policy, "Permissions changed; restart the run");
        }
        // Both projections use the authorized snapshot profile and the same
        // rechecked, owner-visible session as ordinary browser operations.
        let document = from_code && args["document"] == true;
        if name == "browser_snapshot" && (document || args["format"] == "dom") {
            let mut browser = turn.browsers.select(args).await?;
            if turn.refresh.is_some() {
                browser = browser.in_background();
            }
            return if document {
                Box::pin(browser.document(turn, args["scopes"] == true)).await
            } else {
                Box::pin(browser.outline(turn)).await
            };
        }
        if matches!(name, "browser_upload" | "browser_download")
            || (name == "browser_screenshot" && args["model"] == true)
        {
            ensure!(
                !r.turn.conv.unattended() && !turn.conv.unattended(),
                "browser media requires interactive owner"
            );
            return Box::pin(turn.browsers.transfer(turn, name, args, &mut self.tool_media)).await;
        }
        if name == "file_preview" {
            ensure!(
                args["javascript"] != true || (!r.turn.conv.unattended() && !turn.conv.unattended()),
                "JavaScript previews are unavailable in scheduled tasks"
            );
            return crate::file_preview::preview(turn, args, &mut self.tool_media).await;
        }
        if name == "file_read" {
            return crate::media::read(turn, args, &mut self.tool_media).await;
        }
        if crate::runtime::is_tool(name) {
            let depth = self.principal.ids.len();
            // Nested tools can themselves run workers. Bound the parent's future size
            // independently of the largest transport or browser implementation.
            let result = Box::pin(crate::runtime::call(self, turn, name, args)).await;
            self.principal.ids.truncate(depth);
            self.principal.grants.truncate(depth);
            result
        } else {
            Box::pin(super::dispatch(turn, &r.features, &r.mcp, &r.capabilities, name, args)).await
        }
    }
}

#[test]
fn code_discovery_excludes_non_callable_tools() {
    for name in [
        "tool_search",
        "tool_execute",
        "ask_user",
        "browser_dialog",
        "browser_request_help",
        "goal_update",
        "runtime_run",
        "fetch",
        "capsule_save",
    ] {
        assert!(!callable(name), "{name}");
    }
    for name in ["browser_snapshot", "time_now", "capsule__sample__lookup", "notes_search"] {
        assert!(callable(name), "{name}");
    }
}

impl AgentManifest {
    pub(super) fn bindings(&self, inline: bool) -> unum_proto::runtime::Bindings {
        let r = self;
        let searchable = r.catalog.names().any(|name| r.capabilities.has(name) && callable(name));
        unum_proto::runtime::Bindings {
            search: r.capabilities.has("tool_search") && searchable,
            call: searchable
                || r.specs.iter().any(|s| r.capabilities.has(&s.function.name) && callable(&s.function.name)),
            document: inline && r.capabilities.has("browser_snapshot"),
            read: r.capabilities.has("file_read"),
            write: r.capabilities.has("file_send"),
            fetch: r.capabilities.has("fetch"),
        }
    }
}

#[test]
fn capsule_grants_are_exact_and_bind_aliases_before_defaults() -> Result<()> {
    let mut grants = CapsuleAccess::default();
    for tool in [
        "env_exec",
        "browser_open",
        "file_copy",
        "file_send",
        "fetch",
        "mcp_add",
        "capsule_save",
        "tool_execute",
        "*",
    ] {
        grants.tools.insert(tool.into(), "allow".into());
    }
    grants.environments.insert("work".into(), Some("paired".into()));
    grants.profiles.insert("web".into(), Some("profile-id".into()));
    grants.profiles.insert("unset".into(), None);
    let p = Principal { ids: vec!["app".into()], grants: vec![grants] };
    for name in ["fetch", "mcp_add", "capsule_save", "tool_execute", "time_now"] {
        assert!(p.bind(name, &mut json!({})).is_err(), "{name}");
    }
    for name in ["env_exec", "file_copy"] {
        assert!(p.bind(name, &mut json!({})).is_err());
        assert!(p.bind(name, &mut json!({"env":"paired"})).is_err());
        let mut args = json!({"env":"work"});
        p.bind(name, &mut args)?;
        assert_eq!(args["env"], "paired");
    }
    assert!(p.bind("file_send", &mut json!({"files":[{"path":"a"}]})).is_err());
    for mut args in [json!({}), json!({"profile":"unset"}), json!({"profile":"profile-id"})] {
        assert!(p.bind("browser_open", &mut args).is_err());
    }
    let mut args = json!({"profile":"web"});
    p.bind("browser_open", &mut args)?;
    assert_eq!(args["profile"], "profile-id");
    Ok(())
}

#[test]
fn capsule_browser_variants_require_exact_grants_and_bound_profiles() -> Result<()> {
    for (name, mut args) in [
        ("browser_snapshot", json!({"document":true})),
        ("browser_snapshot", json!({"format":"dom"})),
        ("browser_upload", json!({"ref":1})),
        ("browser_download", json!({"ref":2})),
        ("browser_screenshot", json!({"model":true})),
    ] {
        let mut grant = CapsuleAccess::default();
        grant.profiles.insert("web".into(), Some("bound".into()));
        let mut p = Principal { ids: vec!["app".into()], grants: vec![grant] };
        args["profile"] = json!("web");
        assert!(p.bind(name, &mut args).is_err());
        p.grants[0].tools.insert(name.into(), "ask".into());
        assert!(p.requires_approval(name)?);
        p.bind(name, &mut args)?;
        assert_eq!(args["profile"], "bound");
        assert!(p.bind(name, &mut args).is_err());
    }
    Ok(())
}

#[tokio::test]
async fn capsule_dispatch_uses_only_the_leaf_grants_and_rechecks_ancestors() -> Result<()> {
    use crate::{api::turn_deps, test_app::TestApp};
    let test = TestApp::new().await?;
    let app = &test.app;
    let conv = app.conversations.create("capsule", None).await?;
    for (id, name) in [("outer", "env_list"), ("inner", "time_now")] {
        let manifest = json!({"permissions":{"tools":[name]},"tools":{"check":{
            "description":"Check","entry":"check.js","calls":["file_read"],"inputSchema":{"type":"object"}
        }}});
        let source = serde_json::from_value(json!({"id":id,"title":"Check","revision":0,
            "files":{"capsule.json":manifest.to_string(),"check.js":"export default async () => 1",
                "server.js":"export default {fetch(){return Response.json(null)}}"}}))?;
        app.runtime.put_capsule(source, false).await?;
        let mut grant = access::load(app, id).await?;
        grant.tools.insert(name.into(), "allow".into());
        grant.tools.insert("file_read".into(), "deny".into());
        access::save(app, id, grant).await?;
    }
    let mut profiles = app.store.agent_profiles().await?;
    profiles.agents[0].permissions = [
        ("time_now".into(), Decision::Deny),
        ("tool_search".into(), Decision::Deny),
        ("capsule:run:inner".into(), Decision::Deny),
    ]
    .into();
    app.store.set_agent_profiles(profiles).await?;
    let deps = turn_deps(app, &conv, LlmClient::unconfigured(), None).await?;
    let turn = deps.turn(&conv);
    let manifest = registry(&turn).await?;
    let runner = Runner { turn: &turn, manifest: &manifest, system: "", worker: None };
    let mut host = CodeHost::new(&runner);
    assert!(host.bindings(false).document);
    assert_eq!(host.bindings(true).document, host.has("browser_snapshot"));
    assert!(!host.has("time_now") && !host.has("capsule__inner__check"));
    assert!(host.invoke("time_now", json!({})).await.is_err());
    host.enter("outer").await?;
    assert!(host.invoke("time_now", json!({})).await.is_err());
    host.enter("inner").await?;
    assert!(host.enter("outer").await.is_err());
    let query = json!({"names":["time_now","file_read","env_list"]});
    let matches = host.search(&query).await?;
    assert!(
        matches.contains("time_now") && !matches.contains("file_read") && !matches.contains("env_list"),
        "{matches}"
    );
    host.invoke("time_now", json!({})).await?;
    assert!(host.invoke("env_list", json!({})).await.is_err());
    let mut grant = access::load(app, "outer").await?;
    grant.tools.insert("env_list".into(), "deny".into());
    access::save(app, "outer", grant).await?;
    assert!(host.invoke("time_now", json!({})).await.is_err());
    assert!(host.search(&query).await.is_err());
    Ok(())
}

#[tokio::test]
async fn standing_capsule_read_is_pending_and_bound_to_one_snapshot() -> Result<()> {
    use crate::{api::turn_deps, test_app::TestApp};
    use unum_proto::client::{CoreToClient, RequestResponse};
    let test = TestApp::new().await?;
    let app = &test.app;
    let conv = app.conversations.create("approval", None).await?;
    let manifest = json!({"tools":{},"permissions":{"tools":["time_now"]}});
    let source = serde_json::from_value(json!({"id":"clock","title":"Clock","revision":0,
        "files":{"capsule.json":manifest.to_string(),"server.js":"export default {fetch(){return Response.json(null)}}"}}))?;
    app.runtime.put_capsule(source, false).await?;
    let mut access = access::load(app, "clock").await?;
    access.tools.insert("time_now".into(), "ask".into());
    access::save(app, "clock", access).await?;
    let deps = turn_deps(app, &conv, LlmClient::unconfigured(), None).await?;
    let turn = deps.turn(&conv);
    let manifest = registry(&turn).await?;
    let runner = Runner { turn: &turn, manifest: &manifest, system: "", worker: None };
    let mut host = CodeHost::new(&runner);
    host.enter("clock").await?;
    let mut events = conv.open().events;
    let answer = async {
        loop {
            if let CoreToClient::Request { id, request } = events.recv().await? {
                assert!(matches!(request, RequestKind::Approval {
                    subject: Some(ApprovalSubject::Capsule { id }), remember_chat: true,
                    remember_tool: true, remember_service: false, ..
                } if id == "clock"));
                return conv.respond(&app.vault, id, RequestResponse::ApproveTool).await;
            }
        }
    };
    let (result, response) = tokio::time::timeout(std::time::Duration::from_secs(5), async {
        tokio::join!(host.invoke("time_now", json!({})), answer)
    })
    .await?;
    response?;
    result?;
    assert!(host.remembers_tool("time_now"));
    let mut saved = access::load(app, "clock").await?;
    assert_eq!(saved.tools["time_now"], "ask");
    saved.tools.insert("time_now".into(), "deny".into());
    access::save(app, "clock", saved).await?;
    assert!(host.invoke("time_now", json!({})).await.is_err());
    Ok(())
}

#[tokio::test]
async fn standing_origin_commits_only_after_success_and_never_grants_other_sites() -> Result<()> {
    use crate::{api::turn_deps, test_app::TestApp};
    use unum_proto::client::{CoreToClient, RequestResponse};
    let test = TestApp::new().await?;
    let app = &test.app;
    let conv = app.conversations.create("origin", None).await?;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let origin = format!("http://{}", listener.local_addr()?);
    let server = tokio::spawn(async move {
        axum::serve(listener, axum::Router::new().route("/feed", axum::routing::get(|| async { "ok" })))
            .await
            .unwrap()
    });
    let other = "https://other.test";
    let manifest = json!({"permissions":{"network":[origin,other]},"tools":{"read":{"entry":"read.js","description":"Read","inputSchema":{"type":"object"},"fetch":[{"url":format!("{origin}/feed"),"methods":["GET"]}]}}});
    let source = serde_json::from_value(
        json!({"id":"reader","title":"Reader","revision":0,"files":{"capsule.json":manifest.to_string(),"server.js":"export default {fetch(){return Response.json(null)}}","read.js":format!("export default async (_,ctx) => (await ctx.fetch('{origin}/feed')).text()")}}),
    )?;
    app.runtime.put_capsule(source, false).await?;
    let mut grant = access::load(app, "reader").await?;
    grant.network.insert(origin.clone(), "ask".into());
    access::save(app, "reader", grant).await?;
    let deps = turn_deps(app, &conv, LlmClient::unconfigured(), None).await?;
    let turn = deps.turn(&conv);
    let manifest = registry(&turn).await?;
    let runner = Runner { turn: &turn, manifest: &manifest, system: "", worker: None };
    let mut host = CodeHost::new(&runner);
    let mut events = conv.open().events;
    let answer = async {
        loop {
            if let CoreToClient::Request { id, request } = events.recv().await? {
                assert!(
                    matches!(request,RequestKind::Approval{subject:Some(ApprovalSubject::Capsule{id}),remember_chat:true,remember_tool:true,arguments,..} if id=="reader" && arguments["origin"]==origin)
                );
                return conv.respond(&app.vault, id, RequestResponse::ApproveTool).await;
            }
        }
    };
    let args = json!({});
    let (result, response) = tokio::time::timeout(std::time::Duration::from_secs(12), async {
        tokio::join!(Box::pin(host.dispatch("capsule__reader__read", &args)), answer)
    })
    .await?;
    response?;
    assert_eq!(serde_json::from_str::<Value>(&result?)?["result"], "ok");
    let updated = access::load(app, "reader").await?;
    assert_eq!(updated.network[&origin], "allow");
    assert_eq!(updated.network[other], "inherit");
    server.abort();
    Ok(())
}

#[tokio::test]
async fn inline_fetch_errors_recover_but_writes_and_denials_stop() -> Result<()> {
    use crate::{api::turn_deps, test_app::TestApp};
    use tokio::io::AsyncReadExt;
    let test = TestApp::new().await?;
    let app = &test.app;
    let conv = app.conversations.create("fetch", None).await?;
    let deps = turn_deps(app, &conv, LlmClient::unconfigured(), None).await?;
    let turn = deps.turn(&conv);
    let manifest = registry(&turn).await?;
    let runner = Runner { turn: &turn, manifest: &manifest, system: "", worker: None };
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let url = format!("http://{}/feed", listener.local_addr()?);
    let server = tokio::spawn(async move {
        let mut methods = vec![];
        for _ in 0..3 {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut data = vec![];
            while !data.ends_with(b"\r\n\r\n") {
                data.push(socket.read_u8().await.unwrap());
            }
            methods.push(std::str::from_utf8(&data).unwrap().split_whitespace().next().unwrap().to_owned());
        }
        methods
    });
    let invoke = async |code: &str| {
        let mut host = CodeHost::new(&runner);
        let args =
            json!({"fetch":[{"url":url,"methods":["GET","POST"]}],"code":code.replace("URL_HERE",&url)});
        Box::pin(host.dispatch("runtime_run", &args)).await
    };
    let ok = invoke("try{await fetch('URL_HERE')}catch(e){return [e.name,e.code,e.retryable]}").await?;
    assert_eq!(serde_json::from_str::<Value>(&ok)?["result"], json!(["TypeError", "FETCH_TRANSPORT", false]));
    let uncaught = invoke("await fetch('URL_HERE')").await.unwrap_err();
    assert_eq!(uncaught.downcast_ref::<RuntimeFault>().unwrap().code, "FETCH_TRANSPORT");
    let denied =
        invoke("try{await fetch('URL_HERE/not-granted')}catch(e){return 'caught'}").await.unwrap_err();
    assert!(denied.to_string().contains("outside approved"));
    let write =
        invoke("try{await fetch('URL_HERE',{method:'POST'})}catch(e){return 'caught'}").await.unwrap_err();
    assert!(write.is::<crate::runtime::UnknownWrite>(), "{write:?}");
    assert_eq!(
        tokio::time::timeout(std::time::Duration::from_secs(4), server).await??,
        ["GET", "GET", "POST"]
    );
    Ok(())
}

#[tokio::test]
async fn binary_file_save_reopen_upload_and_relay() -> Result<()> {
    use crate::{api::turn_deps, test_app::TestApp};
    use axum::{
        body::Bytes,
        routing::{get, put},
    };
    let test = TestApp::new().await?;
    let app = &test.app;
    let conv = app.conversations.create("binary", None).await?;
    let deps = turn_deps(app, &conv, LlmClient::unconfigured(), None).await?;
    let turn = deps.turn(&conv);
    let manifest = registry(&turn).await?;
    let runner = Runner { turn: &turn, manifest: &manifest, system: "", worker: None };
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let root = format!("http://{}/", listener.local_addr()?);
    let bytes = Bytes::from((0..300001).map(|n| n as u8).collect::<Vec<_>>());
    let src = bytes.clone();
    let expected = bytes.clone();
    let routes = axum::Router::new()
        .route("/src", get(move || async move { src }))
        .route("/dst", put(move |data: Bytes| async move { if data == expected { "valid" } else { "bad" } }))
        .route(
            "/form",
            put(move |h: axum::http::HeaderMap, data: Bytes| async move {
                if h["content-type"].to_str().unwrap().starts_with("multipart/form-data; boundary=")
                    && data.windows(3).any(|p| p == [253, 254, 255])
                    && data.len() > 300001
                {
                    "form"
                } else {
                    "bad"
                }
            }),
        );
    let server = tokio::spawn(async move { axum::serve(listener, routes).await.unwrap() });
    let mut host = CodeHost::new(&runner);
    let request = json!({"write":["data.bin"],"fetch":[{"url":root,"methods":["GET","PUT"]}],"code":r#"
        const get=()=>fetch('ROOTsrc');
        const relayed=await fetch('ROOTdst',{method:'PUT',body:(await get()).body,duplex:'half'});
        const result=await relayed.text();
        const file=await files.save('data.bin',(await get()).body);
        return [result,file.id,file.size];
    "#.replace("ROOT",&root)});
    let output: Value = serde_json::from_str(&Box::pin(host.dispatch("runtime_run", &request)).await?)?;
    assert_eq!(output["result"][0], "valid");
    assert_eq!(output["result"][2], 300001);
    let id = output["result"][1].as_str().unwrap();
    assert_eq!(app.attachments.bytes(id.parse()?).await?, bytes);
    let args = json!({"read":[id],"fetch":[{"url":root,"methods":["PUT"]}],"code":r#"
        const file=await files.open('FILE_ID');
        const form=new FormData();form.append('data',file);
        const put=async(path,body)=>await (await fetch('ROOT'+path,{method:'PUT',body,duplex:'half'})).text();
        return [file instanceof File,await put('dst',file.stream()),await put('form',form)];
    "#.replace("ROOT",&root).replace("FILE_ID",id)});
    let mut host = CodeHost::new(&runner);
    let output: Value = serde_json::from_str(&Box::pin(host.dispatch("runtime_run", &args)).await?)?;
    assert_eq!(output["result"], json!([true, "valid", "form"]));
    server.abort();
    Ok(())
}

/// Loopback and a disposable local object store only. Keep the GiB run opt-in.
#[tokio::test]
#[ignore = "large local transfer fixture"]
async fn gib_file_transfer_contract() -> Result<()> {
    use crate::{api::turn_deps, test_app::TestApp};
    use axum::{
        body::{Body, Bytes},
        routing::{get, put},
    };
    use futures::TryStreamExt;
    use sha2::{Digest, Sha256};
    ensure!(std::env::var_os("CORE_FILES_S3_BUCKET").is_none(), "requires a local object store");
    let test = TestApp::new().await?;
    let app = &test.app;
    app.runtime.control.apply(
        1,
        unum_proto::runtime::ResourcePolicy {
            heap_mib: 32,
            active_seconds: 240,
            fetch_seconds: 20,
            wall_seconds: 600,
            ..Default::default()
        },
    );
    let conv = app.conversations.create("big", None).await?;
    let deps = turn_deps(app, &conv, LlmClient::unconfigured(), None).await?;
    let turn = deps.turn(&conv);
    let manifest = registry(&turn).await?;
    let runner = Runner { turn: &turn, manifest: &manifest, system: "", worker: None };
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let root = format!("http://{}/", listener.local_addr()?);
    let block = Bytes::from((0..1048576).map(|i| i as u8).collect::<Vec<_>>());
    let mut digest = Sha256::new();
    for _ in 0..1024 {
        digest.update(&block);
    }
    let expected = hex::encode(digest.finalize());
    let routes = axum::Router::new()
        .route(
            "/src",
            get(move || async move {
                Body::from_stream(futures::stream::iter(
                    std::iter::repeat_n(block, 1024).map(Ok::<_, std::io::Error>),
                ))
            }),
        )
        .route(
            "/dst",
            put(move |data: Body| async move {
                let mut input = data.into_data_stream();
                let mut digest = Sha256::new();
                while let Some(part) = input.try_next().await.unwrap() {
                    digest.update(part);
                }
                hex::encode(digest.finalize())
            }),
        );
    let server = tokio::spawn(async move { axum::serve(listener, routes).await.unwrap() });
    let run = async |args: Value| -> Result<Value> {
        let mut host = CodeHost::new(&runner);
        let t = std::time::Instant::now();
        let out: Value = serde_json::from_str(&Box::pin(host.dispatch("runtime_run", &args)).await?)?;
        eprintln!("transfer elapsed {:?}", t.elapsed());
        Ok(out["result"].clone())
    };
    let grants = json!([{"url":root,"methods":["GET","PUT"]}]);
    let file=run(json!({"fetch":grants,"write":["test.bin"],"code":"const file=await files.create('test.bin'); await (await fetch('ROOTsrc')).body.pipeTo(file.writable); return file.result".replace("ROOT",&root)})).await?;
    assert_eq!(file["size"], 1073741824);
    let id = file["id"].as_str().unwrap();
    let uploaded=run(json!({"fetch":grants,"read":[id],"code":"const f=await files.open('FID');return (await fetch('ROOTdst',{method:'PUT',body:f.stream(),duplex:'half'})).text()".replace("FID",id).replace("ROOT",&root)})).await?;
    assert_eq!(uploaded, expected);
    let relay=run(json!({"fetch":grants,"code":"const r=await fetch('ROOTsrc');return (await fetch('ROOTdst',{method:'PUT',body:r.body,duplex:'half'})).text()".replace("ROOT",&root)})).await?;
    assert_eq!(relay, expected);
    server.abort();
    Ok(())
}

#[tokio::test]
async fn wall_timeout_after_post_is_unknown_and_not_retried() -> Result<()> {
    use crate::{api::turn_deps, test_app::TestApp};
    let test = TestApp::new().await?;
    let app = &test.app;
    app.runtime
        .control
        .apply(1, unum_proto::runtime::ResourcePolicy { wall_seconds: 2, ..Default::default() });
    let conv = app.conversations.create("wall", None).await?;
    let deps = turn_deps(app, &conv, LlmClient::unconfigured(), None).await?;
    let turn = deps.turn(&conv);
    let manifest = registry(&turn).await?;
    let runner = Runner { turn: &turn, manifest: &manifest, system: "", worker: None };
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let url = format!("http://{}/write", listener.local_addr()?);
    let hits = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let count = hits.clone();
    let router = axum::Router::new().route(
        "/write",
        axum::routing::post(move || async move {
            count.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            std::future::pending::<String>().await
        }),
    );
    let server = tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
    let mut host = CodeHost::new(&runner);
    let args = json!({"fetch":[{"url":url,"methods":["POST"]}],"code":"await fetch('DEST',{method:'POST',body:'test'})".replace("DEST",&url)});
    let e = Box::pin(host.dispatch("runtime_run", &args)).await.unwrap_err();
    server.abort();
    let (_, detail) = tool_failure(Uuid::new_v4(), &e);
    let value: Value = serde_json::from_str(&detail.unwrap())?;
    assert_eq!(value["code"], "RUNTIME_WALL_TIMEOUT");
    assert_eq!(value["outcome"], "unknown");
    assert_eq!(value["retryable"], false);
    assert_eq!(hits.load(std::sync::atomic::Ordering::Relaxed), 1);
    Ok(())
}
