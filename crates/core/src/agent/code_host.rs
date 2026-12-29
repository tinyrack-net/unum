//! Parent-side bridge. A guest cannot choose its own grants, activity IDs or budget.
use super::*;
use crate::runtime::callable;
use anyhow::ensure;
use unum_runtime::limits;

pub(crate) struct CodeHost<'a> {
    runner: &'a Runner<'a>,
    stack: Vec<String>,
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
            stack: vec![],
            budget: Default::default(),
        }
    }
    pub(crate) fn capsule_stack(&self) -> &[String] {
        &self.stack
    }
    pub(crate) fn enter(&mut self, name: &str) -> Result<()> {
        ensure!(!self.stack.iter().any(|s| s == name), "recursive capsule");
        limits::check("capsule depth", self.stack.len() + 1, 4)?;
        self.stack.push(name.to_owned());
        Ok(())
    }
    pub(crate) fn has(&self, name: &str) -> bool {
        self.runner.capabilities.has(name)
    }
    pub(crate) fn bindings(&self, inline: bool) -> unum_proto::runtime::Bindings {
        let r = self.runner;
        r.manifest.bindings(inline && r.worker.is_none() && !r.turn.conv.unattended())
    }
    pub(crate) async fn search(&mut self, query: &Value) -> Result<String> {
        let r = self.runner;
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
                    self.stack.is_empty() && r.worker.is_none() && !conv.unattended(),
                    "browser.document requires interactive inline code"
                );
                r.turn.browsers.select(&args).await?.document(r.turn).await
            } else {
                self.dispatch(name, &args).await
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
        let r = self.runner;
        if name == "browser_dialog" {
            ensure!(self.stack.is_empty() && r.worker.is_none(), "dialog requires interactive owner");
        }
        if name == "browser_snapshot" && args["format"] == "dom" {
            ensure!(
                self.stack.is_empty() && r.worker.is_none() && !r.turn.conv.unattended(),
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
        if matches!(name, "browser_upload" | "browser_download")
            || (name == "browser_screenshot" && args["model"] == true)
        {
            ensure!(
                self.stack.is_empty() && r.worker.is_none() && !turn.conv.unattended(),
                "browser media requires interactive owner"
            );
            return turn.browsers.transfer(turn, name, args, &mut self.tool_media).await;
        }
        if name == "file_preview" {
            ensure!(
                args["javascript"] != true || self.stack.is_empty(),
                "capsules cannot run files in the preview browser"
            );
            return crate::file_preview::preview(turn, args, &mut self.tool_media).await;
        }
        if name == "file_read" {
            return crate::media::read(turn, args, &mut self.tool_media).await;
        }
        if crate::runtime::is_tool(name) {
            let depth = self.stack.len();
            let result = crate::runtime::call(self, turn, name, args).await;
            self.stack.truncate(depth);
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
