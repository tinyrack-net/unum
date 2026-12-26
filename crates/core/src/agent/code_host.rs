//! Parent-side bridge. A guest cannot choose its own grants, activity IDs or budget.
use super::*;
use anyhow::ensure;
use unum_runtime::limits;

#[derive(Default)]
struct Budget {
    calls: usize,
    bytes: usize,
}
impl Budget {
    fn charge(&mut self, args: usize) -> Result<()> {
        limits::check("code tool call", self.calls + 1, limits::TOOL_CALLS)?;
        limits::check("tool argument bytes", args, limits::TOOL_ARGS)?;
        self.calls += 1;
        Ok(())
    }
    fn record(&mut self, size: usize) -> Result<()> {
        limits::check("tool response bytes", size, limits::TOOL_RESPONSE)
            .and_then(|_| {
                limits::check("cumulative tool response bytes", self.bytes + size, limits::TOOL_TOTAL)
            })
            .map_err(|e| anyhow::anyhow!("{e}; narrow the request; do not repeat writes"))?;
        self.bytes += size;
        Ok(())
    }
}

pub(crate) struct CodeHost<'a> {
    runner: &'a Runner<'a>,
    stack: Vec<String>,
    budget: Budget,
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
        Self { runner, tool_media: vec![], pins: None, stack: vec![], budget: Budget::default() }
    }
    pub(crate) fn enter(&mut self, name: &str) -> Result<()> {
        ensure!(!self.stack.iter().any(|s| s == name), "recursive capsule");
        limits::check("capsule depth", self.stack.len() + 1, 4)?;
        self.stack.push(name.to_owned());
        Ok(())
    }
    fn result(&mut self, output: String) -> Result<Value> {
        self.budget.record(output.len())?;
        Ok(serde_json::from_str(&output).unwrap_or(Value::String(output)))
    }
    pub(crate) async fn search(&mut self, query: &Value) -> Result<Value> {
        self.budget.charge(query.to_string().len())?;
        let r = self.runner;
        ensure!(r.specs.iter().any(|s| s.function.name == "tool_search"), "tool_search unavailable");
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
                            | "goal_get"
                            | "goal_control"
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
        let r = self.runner;
        let raw = args.to_string();
        self.budget.charge(raw.len())?;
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
                r.turn.browsers.select(&args).await?.document(r.turn).await?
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
            return r.turn.browsers.select(args).await?.outline(r.turn).await;
        }
        let visible;
        let turn = if let Some(w) = r.worker {
            w.recheck(r.turn, name, r.mcp).await?;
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
            super::dispatch(turn, r.features, r.mcp, name, args).await
        }
    }
}

#[test]
fn shared_code_budget_boundaries() -> Result<()> {
    let mut budget = Budget::default();
    assert!(budget.charge(256 * 1024 + 1).unwrap_err().to_string().contains("actual=262145 limit=262144"));
    for _ in 0..256 {
        budget.charge(256 * 1024)?;
    }
    assert!(budget.charge(0).unwrap_err().to_string().contains("actual=257 limit=256"));
    assert!(
        budget.record(8 * limits::MIB + 1).unwrap_err().to_string().contains("actual=8388609 limit=8388608")
    );
    for _ in 0..8 {
        budget.record(8 * limits::MIB)?;
    }
    let error = budget.record(1).unwrap_err().to_string();
    assert!(
        error.contains("cumulative")
            && error.contains("actual=67108865 limit=67108864")
            && error.contains("do not repeat writes")
    );
    Ok(())
}
