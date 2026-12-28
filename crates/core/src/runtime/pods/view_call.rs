//! A page may call only tools its own installed manifest explicitly exposes.
//! No agent or ambient tool dispatcher. The same view policy, generation,
//! write claim, worker budget and HTTPS transport apply as for server.js.
use super::super::{execution_code, project, run_approval};
use super::*;
use serde::Deserialize;
use serde_json::json;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Call {
    tool: String,
    args: Value,
}

impl Resources {
    pub(super) async fn view_call(
        &self,
        app: &crate::UserScope,
        id: &str,
        input: PodHttpInput,
    ) -> Result<PodHttpOutput> {
        let PodHttpInput { revision, generation, request } = input;
        let generation = generation.context("generation required")?;
        ensure!(
            request.method == "POST" && request.content_type.as_deref() == Some("application/json"),
            "expected JSON POST"
        );
        let body = request.body.clone().context("missing body")?;
        let (mut state, mut req) = self
            .prepare_action(id, revision, Some(generation), Action::Http(request), Access::Browser)
            .await?;
        let error = |status, code: &str| PodHttpOutput {
            revision,
            generation,
            response: PodResponse {
                status,
                content_type: "application/json".into(),
                body: json!({"ok":false,"error":code}).to_string(),
            },
        };
        let Ok(Call { tool, args }) = serde_json::from_str::<Call>(&body) else {
            return Ok(error(400, "invalid_arguments"));
        };
        if !project::ident(&tool) || !args.is_object() {
            return Ok(error(400, "invalid_arguments"));
        }
        let p = self.db.policy().await?;
        ensure!(p.revision == state.policy_revision, Changed);
        let Ok(def) = Self::exposed_tool(&req, &tool) else { return Ok(error(403, "not_exposed")) };
        match run_approval(&p, "runtime_run", id, Some(&tool), &args, Decision::Auto) {
            Err(_) => return Ok(error(403, "denied")),
            Ok(true) => return Ok(error(403, "approval_required")),
            Ok(false) => {}
        }
        let Ok(script) = def.script(&req.modules, &args, false) else {
            return Ok(error(400, "invalid_arguments"));
        };
        if !script.read.is_empty()
            || !script.write.is_empty()
            || script.fetch.iter().any(|g| g.credential.is_some() || g.methods.iter().any(|m| m != "GET"))
            || script.calls.iter().any(|n| !super::personal_call(n))
        {
            return Ok(error(403, "unsupported_scope"));
        }
        if (!state.internet && !script.fetch.is_empty()) || (!state.personal_data && !script.calls.is_empty())
        {
            return Ok(error(403, "denied"));
        }
        req.args = args;
        req.code = execution_code(&script, true);
        req.tests.clone_from(&script.tests);
        let out = match grants::execute_tool(app, id, &mut state, &script, req).await {
            Ok(out) => out,
            Err(e) if e.is::<Changed>() => return Err(e),
            Err(_) => return Ok(error(500, if state.claimed { "outcome_unknown" } else { "tool_failed" })),
        };
        if out.error.is_some()
            || out.tests.iter().any(|t| t.error.is_some())
            || !out.files.is_empty()
            || !out.binary_files.is_empty()
        {
            return Ok(error(500, if state.claimed { "outcome_unknown" } else { "tool_failed" }));
        }
        let body = json!({"ok":true,"result":out.result}).to_string();
        if body.len() > MAX_HTML {
            return Ok(error(413, if state.claimed { "outcome_unknown" } else { "result_too_large" }));
        }
        self.check_scope(app)?;
        let (revision, generation) = self.commit_pod(id, state, out).await?;
        Ok(PodHttpOutput {
            revision,
            generation,
            response: PodResponse { status: 200, content_type: "application/json".into(), body },
        })
    }
    fn exposed_tool(req: &Execution, tool: &str) -> Result<project::Definition> {
        let raw = req.args["view_manifest"].as_str().context("missing manifest")?;
        let manifest: Value = serde_json::from_str(raw)?;
        let def = project::definition(&req.modules, tool, manifest["tools"][tool].clone())?;
        ensure!(def.view, "private tool");
        Ok(def)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_app::TestApp;
    #[tokio::test]
    async fn view_sdk_exposes_only_declared_tools_and_commits_once() -> Result<()> {
        let test = TestApp::new().await?;
        let app = &test.app;
        let r = &app.runtime;
        let mut spec = json!({"description":"Test","entry":"main.js","inputSchema":{"type":"object","required":["n"],"properties":{"n":{"type":"integer"}}}});
        let mut tools = json!({"hidden":spec});
        spec["view"] = json!(true);
        tools["plus"] = spec.clone();
        spec["entry"] = json!("bad.js");
        tools["bad"] = spec.clone();
        spec["calls"] = json!(["env_exec"]);
        tools["host"] = spec;
        let files=Files::from([
            ("capsule.json".into(),json!({"tools":tools}).to_string()),
            ("public/app.html".into(),"<main/>".into()),("public/app.js".into(),String::new()),("public/app.css".into(),String::new()),
            ("server.js".into(),"export default {async fetch(r,e){return Response.json(await e.storage.get('n'))}}".into()),
            ("main.js".into(),"export default async ({n},{storage})=>{await storage.set('n',n+1);return n+1}".into()),
            ("bad.js".into(),"export default async ({n},{storage})=>{await storage.set('n',n);throw Error('private test detail')}".into())]);
        r.put_pod(
            PodSource {
                id: "demo".into(),
                title: "Demo".into(),
                revision: 0,
                description: None,
                icon: None,
                color: None,
                files,
                code: String::new(),
            },
            false,
        )
        .await?;
        let input = |tool: &str, args: Value, generation| PodHttpInput {
            revision: 1,
            generation: Some(generation),
            request: PodRequest {
                path: "/api/__unum/call".into(),
                method: "POST".into(),
                content_type: Some("application/json".into()),
                body: Some(json!({"tool":tool,"args":args}).to_string()),
            },
        };
        let call = |input| r.pod_http(app, "demo", input, Access::Browser);
        let args = json!({"n":4});
        for (name, code) in [
            ("hidden", "not_exposed"),
            ("capsule__other__go", "invalid_arguments"),
            ("host", "unsupported_scope"),
            ("bad", "tool_failed"),
        ] {
            let res = call(input(name, args.clone(), 0)).await?;
            assert_eq!(res.generation, 0);
            assert_eq!(serde_json::from_str::<Value>(&res.response.body)?, json!({"ok":false,"error":code}));
        }
        assert_eq!(call(input("plus", json!({}), 0)).await?.response.status, 400);
        assert!(
            r.pod_http(app, "demo", input("plus", args.clone(), 0), Access::Owner(&Policy::default()))
                .await
                .is_err()
        );
        let ok = call(input("plus", args.clone(), 0)).await?;
        assert_eq!(serde_json::from_str::<Value>(&ok.response.body)?, json!({"ok":true,"result":5}));
        assert_eq!(ok.generation, 1);
        assert!(call(input("plus", args.clone(), 0)).await.is_err());
        let mut p = app.store.policy().await?;
        p.rules.insert("capsule__demo__plus".into(), Decision::Deny);
        app.store.set_policy(p).await?;
        assert_eq!(call(input("plus", args, 1)).await?.response.status, 403);
        assert_eq!(r.snapshot("demo").await?.storage["n"], 5);
        Ok(())
    }
}
