//! Parent-side bridge. A guest cannot choose its own grants, activity IDs or budget.
use super::*;
use anyhow::ensure;

pub(crate) struct CodeHost<'a> {
    runner: &'a Runner<'a>,
    stack: Vec<String>,
    remaining: usize,
    bytes: usize,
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

impl<'a> CodeHost<'a> {
    pub(super) fn new(runner: &'a Runner<'a>) -> Self {
        Self { runner, tool_media: vec![], pins: None, stack: vec![], remaining: 32, bytes: 4 * 1024 * 1024 }
    }
    pub(crate) fn enter(&mut self, name: &str) -> Result<()> {
        ensure!(
            self.stack.len() < 4 && !self.stack.iter().any(|s| s == name),
            "recursive capsule or depth limit"
        );
        self.stack.push(name.to_owned());
        Ok(())
    }
    fn charge(&mut self) -> Result<()> {
        self.remaining = self.remaining.checked_sub(1).context("code tool call limit reached")?;
        Ok(())
    }
    fn result(&mut self, output: String) -> Result<Value> {
        ensure!(
            output.len() <= 512 * 1024 && output.len() <= self.bytes,
            "tool result too large; narrow the request; do not repeat writes"
        );
        self.bytes -= output.len();
        Ok(serde_json::from_str(&output).unwrap_or(Value::String(output)))
    }
    pub(crate) async fn search(&mut self, query: &Value) -> Result<Value> {
        self.charge()?;
        let r = self.runner;
        authorize(r.turn, r.mcp, "tool_search", query, r.worker).await?;
        self.result(self.runner.catalog.search(query)?)
    }
    pub(crate) fn validate(&self, calls: &[String]) -> Result<()> {
        for name in calls.iter().map(String::as_str) {
            ensure!(
                self.runner.catalog.contains(name)
                    || self.runner.specs.iter().any(|s| s.function.name == name),
                "TOOL_NOT_FOUND: unavailable or policy does not allow {name}"
            );
            ensure!(
                !crate::subagents::is_tool(name)
                    && !matches!(
                        name,
                        "tool_execute"
                            | "tool_search"
                            | "goal_create"
                            | "goal_update"
                            | "ask_user"
                            | "request_credential"
                            | "browser_request_help"
                    )
                    && (!crate::runtime::is_tool(name) || name.starts_with("capsule__")),
                "not callable from code: {name}"
            );
        }
        Ok(())
    }
    pub(crate) async fn invoke(&mut self, name: &str, args: Value) -> Result<Value> {
        self.charge()?;
        let r = self.runner;
        let raw = args.to_string();
        ensure!(raw.len() <= 64 * 1024, "tool arguments too large");
        let (_, mut args) = r.catalog.resolve(r.specs, name, &raw)?;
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
            authorize(r.turn, r.mcp, name, &args, r.worker).await?;
            // Only authorized, declared calls from inline code. A child can forge
            // any frame, but cannot set the parent's capsule stack or turn mode.
            let out = if name == "browser_snapshot" && args["document"] == true {
                ensure!(
                    self.stack.is_empty() && r.worker.is_none() && !conv.unattended(),
                    "browser.document requires interactive inline code"
                );
                r.turn.browsers.document(conv.id).await?
            } else {
                self.dispatch(name, &args).await?
            };
            self.result(out)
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
        if name == "browser_snapshot" && args["format"] == "dom" {
            ensure!(
                self.stack.is_empty() && r.worker.is_none() && !r.turn.conv.unattended(),
                "DOM inspection requires an interactive owner session"
            );
            return r.turn.browsers.outline(r.turn.conv.id).await;
        }
        let visible;
        let turn = if let Some(w) = r.worker {
            w.recheck(r.turn, name, r.mcp).await?;
            visible = Turn { conv: w.parent, policy: r.turn.policy.clone(), ..*r.turn };
            &visible
        } else {
            r.turn
        };
        if name == "file_read" {
            return crate::media::read(turn, args, &mut self.tool_media).await;
        }
        if crate::runtime::is_tool(name) {
            let depth = self.stack.len();
            let result = crate::runtime::call(self, turn, name, args).await;
            self.stack.truncate(depth);
            result
        } else {
            super::dispatch(turn, r.features, r.mcp, name, args).await
        }
    }
}
