//! A page may call only tools its own installed manifest explicitly exposes.
//! No agent or ambient tool dispatcher. The same view policy, revision,
//! external action checks, worker budget and HTTPS transport apply as for server.js.
use super::super::{project, run_approval};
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
        input: CapsuleHttpInput,
    ) -> Result<CapsuleHttpOutput> {
        let CapsuleHttpInput { revision, request } = input;
        ensure!(
            request.method == "POST" && request.content_type.as_deref() == Some("application/json"),
            "expected JSON POST"
        );
        let body = request.body.clone().context("missing body")?;
        let (mut state, mut req) =
            self.prepare_action(id, revision, Action::Http(request), Access::Browser).await?;
        let error = |status, code: &str| CapsuleHttpOutput {
            revision,
            response: CapsuleResponse {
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
        if !script.read.is_empty() || !script.write.is_empty() {
            return Ok(error(403, "unsupported_scope"));
        }
        req.args = args;
        req.code = script.code.clone();
        req.tests.clone_from(&script.tests);
        let out = match grants::execute_tool(app, id, &mut state, &script, req).await {
            Ok(out) => out,
            Err(e) if e.is::<Changed>() => return Err(e),
            Err(e) if e.is::<unum_proto::runtime::RuntimeFault>() => {
                return self
                    .fault_response(id, state, e.downcast_ref::<unum_proto::runtime::RuntimeFault>().unwrap())
                    .await;
            }
            Err(_) => return Ok(error(500, if state.claimed { "outcome_unknown" } else { "tool_failed" })),
        };
        if let Some(fault) = &out.fault {
            return self.fault_response(id, state, fault).await;
        }
        if out.error.is_some()
            || out.tests.iter().any(|t| t.error.is_some())
            || !out.files.is_empty()
            || !out.binary_files.is_empty()
        {
            return Ok(error(500, if state.claimed { "outcome_unknown" } else { "tool_failed" }));
        }
        let body = json!({"ok":true,"result":out.result}).to_string();
        if let Err(f) =
            unum_proto::runtime::RuntimeFault::check_bytes("CAPSULE_OUTPUT_LIMIT", body.len(), MAX_HTML)
        {
            self.control.report(&f);
            return self.fault_response(id, state, &f).await;
        }
        self.check_scope(app)?;
        self.revalidate_view(id, &state).await?;
        Ok(CapsuleHttpOutput {
            revision,
            response: CapsuleResponse { status: 200, content_type: "application/json".into(), body },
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
    async fn view_and_exposed_tool_share_only_approved_reads() -> Result<()> {
        let test = TestApp::new().await?;
        let app = &test.app;
        let r = &app.runtime;
        // Only the server backend may discover this isolated sibling, even
        // though both entry points have the same capsule-wide grants.
        r.manage("capsule_create", &json!({"capsule":"math"})).await?;
        let math =
            json!({"tools":{"sum":{"description":"sum","entry":"op.js","inputSchema":{"type":"object"}}}});
        for (path, content) in [("capsule.json", math.to_string()), ("op.js", "export default ()=>1".into())]
        {
            r.manage("capsule_write", &json!({"capsule":"math","path":path,"content":content})).await?;
        }
        let manifest = json!({"tools":{"clock":{
            "description":"clock","entry":"clock.js","view":true,"inputSchema":{"type":"object"},
            "calls":["time_now", "device_list", "env_list", "file_search", "ask_user", "capsule__math__sum"]
        }}});
        let files = Files::from([
            ("capsule.json".into(), manifest.to_string()),
            ("public/app.html".into(), "<main/>".into()),
            ("public/app.js".into(), String::new()),
            ("public/app.css".into(), String::new()),
            (
                "server.js".into(),
                "export default {async fetch(r,e){return Response.json(await e.UNUM.search({}))}}".into(),
            ),
            (
                "clock.js".into(),
                r#"export default async (_, {tools}) => {
                const {matches} = await tools.search({});
                const clock = await tools.call('time_now', {timezone:'Asia/Seoul'});
                const files = await tools.call('file_search', {query:'missing'});
                const devices = await tools.call('device_list');
                const envs = await tools.call('env_list');
                return [matches.map(m=>m.name).sort(), clock.timezone, files.files, devices, envs];
            }"#
                .into(),
            ),
        ]);
        r.put_capsule(
            CapsuleSource {
                id: "clock".into(),
                title: "Clock".into(),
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
        let call = || {
            r.capsule_http(
                app,
                "clock",
                CapsuleHttpInput {
                    revision: 1,
                    request: CapsuleRequest {
                        path: "/api/__unum/call".into(),
                        method: "POST".into(),
                        content_type: Some("application/json".into()),
                        body: Some(json!({"tool":"clock","args":{}}).to_string()),
                    },
                },
                Access::Browser,
            )
        };
        let search = || {
            r.capsule_http(
                app,
                "clock",
                CapsuleHttpInput {
                    revision: 1,
                    request: CapsuleRequest {
                        path: "/api/list".into(),
                        method: "GET".into(),
                        content_type: None,
                        body: None,
                    },
                },
                Access::Browser,
            )
        };
        assert!(search().await?.response.body.contains("time_now"));
        let mut access = crate::runtime::access::load(app, "clock").await?;
        access.tools.insert("time_now".into(), "ask".into());
        let mut access = crate::runtime::access::save(app, "clock", access).await?;
        assert_eq!(call().await?.response.status, 500);
        for decision in access.tools.values_mut() {
            *decision = "allow".into();
        }
        crate::runtime::access::save(app, "clock", access).await?;
        let mut policy = app.store.policy().await?;
        policy.rules.insert("time_now".into(), Decision::Ask);
        app.store.set_policy(policy).await?;
        assert!(!search().await?.response.body.contains("time_now"));
        assert_eq!(call().await?.response.status, 500);
        let mut policy = app.store.policy().await?;
        policy.rules.insert("time_now".into(), Decision::Auto);
        policy.rules.insert("capsule:run:math".into(), Decision::Auto);
        app.store.set_policy(policy).await?;
        let listing = search().await?;
        assert!(listing.response.body.contains("time_now"));
        assert!(!listing.response.body.contains("ask_user"));
        assert!(listing.response.body.contains("capsule__math__sum"));
        let out = call().await?;
        assert_eq!(
            serde_json::from_str::<Value>(&out.response.body)?,
            json!({"ok":true,"result":[
                ["device_list", "env_list", "file_search", "time_now"], "Asia/Seoul", [], [], []
            ]})
        );
        Ok(())
    }

    #[tokio::test]
    async fn view_sdk_exposes_only_declared_tools_and_rechecks_permissions() -> Result<()> {
        let test = TestApp::new().await?;
        let app = &test.app;
        let r = &app.runtime;
        let mut spec = json!({"description":"Test","entry":"main.js","inputSchema":{"type":"object","required":["n"],"properties":{"n":{"type":"integer"}}}});
        let mut tools = json!({"hidden":spec});
        spec["view"] = json!(true);
        tools["plus"] = spec.clone();
        spec["entry"] = json!("large.js");
        tools["large"] = spec.clone();
        spec["entry"] = json!("bad.js");
        tools["bad"] = spec.clone();
        spec["calls"] = json!(["env_exec"]);
        tools["host"] = spec;
        let files=Files::from([
            ("capsule.json".into(),json!({"tools":tools}).to_string()),
            ("public/app.html".into(),"<main/>".into()),("public/app.js".into(),String::new()),("public/app.css".into(),String::new()),
            ("server.js".into(),"export default {async fetch(r,e){return Response.json('storage' in e)}}".into()),
            ("main.js".into(),"export default async ({n},ctx)=>{if('storage' in ctx || 'db' in ctx || 'DB' in ctx)throw Error();return n+1}".into()),
            ("large.js".into(),"export default async ()=>{return 'x'.repeat(131072)}".into()),
            ("bad.js".into(),"export default async ()=>{throw Error('private test detail')}".into())]);
        r.put_capsule(
            CapsuleSource {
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
        let input = |tool: &str, args: Value| CapsuleHttpInput {
            revision: 1,
            request: CapsuleRequest {
                path: "/api/__unum/call".into(),
                method: "POST".into(),
                content_type: Some("application/json".into()),
                body: Some(json!({"tool":tool,"args":args}).to_string()),
            },
        };
        let call = |input| r.capsule_http(app, "demo", input, Access::Browser);
        let args = json!({"n":4});
        for (name, code) in [
            ("hidden", "not_exposed"),
            ("capsule__other__go", "invalid_arguments"),
            ("host", "tool_failed"),
            ("bad", "tool_failed"),
        ] {
            let res = call(input(name, args.clone())).await?;
            assert_eq!(serde_json::from_str::<Value>(&res.response.body)?, json!({"ok":false,"error":code}));
        }
        let fault = call(input("large", args.clone())).await?;
        let result: Value = serde_json::from_str(&fault.response.body)?;
        assert_eq!(result["error"], "CAPSULE_OUTPUT_LIMIT");
        assert!(result.get("actual").is_none());
        assert_eq!(call(input("plus", json!({}))).await?.response.status, 400);
        assert!(
            r.capsule_http(app, "demo", input("plus", args.clone()), Access::Owner(&Policy::default()))
                .await
                .is_err()
        );
        let ok = call(input("plus", args.clone())).await?;
        assert_eq!(serde_json::from_str::<Value>(&ok.response.body)?, json!({"ok":true,"result":5}));
        assert_eq!(call(input("plus", args.clone())).await?.response.body, ok.response.body);
        let mut p = app.store.policy().await?;
        p.rules.insert("capsule__demo__plus".into(), Decision::Deny);
        app.store.set_policy(p).await?;
        assert_eq!(call(input("plus", args)).await?.response.status, 403);
        Ok(())
    }
}
