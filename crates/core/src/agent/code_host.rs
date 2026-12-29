//! Parent-side bridge. A guest cannot choose its own grants, activity IDs or budget.
use super::*;
use crate::runtime::access;
use crate::runtime::callable;
use anyhow::ensure;
use unum_proto::pods::CapsuleAccess;
use unum_runtime::limits;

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

    pub(super) async fn check(&self, app: &crate::UserScope) -> Result<()> {
        ensure!(app.is_active(), "inactive capsule owner");
        for (id, grant) in self.ids.iter().zip(&self.grants) {
            ensure!(&access::load(app, id).await? == grant, "Capsule access changed; restart the run");
        }
        Ok(())
    }

    pub(super) fn requires_approval(&self, name: &str) -> Result<bool> {
        ensure!(callable(name) && !matches!(name, "fetch" | "mcp_add"), "not callable from capsule: {name}");
        match self.grants.last().and_then(|a| a.tools.get(name)).map(String::as_str) {
            Some("allow") => Ok(false),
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
            budget: Default::default(),
        }
    }
    pub(crate) fn capsule_stack(&self) -> &[String] {
        &self.principal.ids
    }
    pub(crate) async fn enter(&mut self, name: &str) -> Result<()> {
        ensure!(!self.principal.ids.iter().any(|s| s == name), "recursive capsule");
        limits::check("capsule depth", self.principal.ids.len() + 1, 4)?;
        let grant = access::load(self.runner.turn.server, name).await?;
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
                document: false,
            };
        }
        r.manifest.bindings(r.worker.is_none() && !r.turn.conv.unattended())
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
            return self.invoke_as(r, name, args).await;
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
        self.invoke_as(&scoped, name, args).await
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
            authorize(r.turn, &r.mcp, name, &args, r.worker).await?;
            // Only authorized, declared calls from inline code. A child can forge
            // any frame, but cannot set the parent's capsule stack or turn mode.
            if name == "browser_snapshot" && args["document"] == true {
                ensure!(
                    self.principal.ids.is_empty() && r.worker.is_none() && !conv.unattended(),
                    "browser.document requires interactive inline code"
                );
                r.turn.browsers.select(&args).await?.document(r.turn).await
            } else {
                self.dispatch_as(r, name, &args).await
            }
        }
        .await;
        let summary = match &result {
            Ok(_) => "OK".to_string(),
            Err(e) => e.to_string(),
        };
        if let Some(w) = r.worker {
            w.output(result.is_ok(), &summary);
        }
        conv.finish_activity(id, None, result.is_ok(), summary);
        activity.id = None;
        result
    }
    pub(super) async fn dispatch(&mut self, name: &str, args: &Value) -> Result<String> {
        self.dispatch_as(self.runner, name, args).await
    }
    async fn dispatch_as(&mut self, r: &Runner<'_>, name: &str, args: &Value) -> Result<String> {
        if name == "browser_dialog" {
            ensure!(self.principal.ids.is_empty() && r.worker.is_none(), "dialog requires interactive owner");
        }
        if name == "browser_snapshot" && args["format"] == "dom" {
            ensure!(
                self.principal.ids.is_empty() && r.worker.is_none() && !r.turn.conv.unattended(),
                "DOM inspection requires an interactive owner session"
            );
            return r.turn.browsers.select(args).await?.outline(r.turn).await;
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
        if matches!(name, "browser_upload" | "browser_download")
            || (name == "browser_screenshot" && args["model"] == true)
        {
            ensure!(
                self.principal.ids.is_empty() && r.worker.is_none() && !turn.conv.unattended(),
                "browser media requires interactive owner"
            );
            return turn.browsers.transfer(turn, name, args, &mut self.tool_media).await;
        }
        if name == "file_preview" {
            ensure!(
                args["javascript"] != true || self.principal.ids.is_empty(),
                "capsules cannot run files in the preview browser"
            );
            return crate::file_preview::preview(turn, args, &mut self.tool_media).await;
        }
        if name == "file_read" {
            return crate::media::read(turn, args, &mut self.tool_media).await;
        }
        if crate::runtime::is_tool(name) {
            let depth = self.principal.ids.len();
            let result = crate::runtime::call(self, turn, name, args).await;
            self.principal.ids.truncate(depth);
            self.principal.grants.truncate(depth);
            result
        } else {
            super::dispatch(turn, &r.features, &r.mcp, &r.capabilities, name, args).await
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
        app.runtime.put_pod(source, false).await?;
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
