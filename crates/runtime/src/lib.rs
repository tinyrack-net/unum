//! Single-use JavaScript worker. Only the worker initializes QuickJS.
use anyhow::{Result, anyhow, ensure};
use rquickjs::{CatchResultExt, Context, Promise, Runtime};
use std::{
    io::{BufRead, Read, Write},
    time::{Duration, Instant},
};
use unum_proto::runtime::{Execution, Frame, Output, WorkerMessage};
pub mod limits;
mod pod_db;
struct Relative;
impl rquickjs::loader::Resolver for Relative {
    fn resolve<'js>(
        &mut self,
        _: &rquickjs::Ctx<'js>,
        base: &str,
        name: &str,
        _: Option<rquickjs::loader::ImportAttributes<'js>>,
    ) -> rquickjs::Result<String> {
        let reject = || rquickjs::Error::new_resolving(base, name);
        if !(name.starts_with("./") || name.starts_with("../")) || !name.ends_with(".js") {
            return Err(reject());
        }
        let mut parts: Vec<_> = base.split('/').collect();
        parts.pop();
        for part in name.split('/') {
            match part {
                "." => {}
                ".." => {
                    parts.pop().ok_or_else(reject)?;
                }
                "" => return Err(reject()),
                s => parts.push(s),
            }
        }
        Ok(parts.join("/"))
    }
}
const LIMIT: u64 = limits::IPC as u64;

fn read_line() -> Result<String> {
    let mut line = String::new();
    std::io::stdin().lock().take(LIMIT + 2).read_line(&mut line)?;
    ensure!(line.ends_with('\n') && line.len() as u64 <= LIMIT + 1, "invalid worker input");
    Ok(line)
}
fn send(message: WorkerMessage) -> Result<()> {
    let mut stdout = std::io::stdout().lock();
    serde_json::to_writer(&mut stdout, &message)?;
    stdout.write_all(b"\n")?;
    stdout.flush()?;
    Ok(())
}
pub fn worker() -> Result<()> {
    // Reserve native stack headroom even on platforms with a small main stack.
    std::thread::Builder::new()
        .stack_size(4 * limits::STACK)
        .spawn(worker_main)?
        .join()
        .map_err(|_| anyhow!("runtime worker panicked"))?
}
fn worker_main() -> Result<()> {
    let req = serde_json::from_str(&read_line()?)?;
    let out = run(req, |frame| {
        send(WorkerMessage::Call(frame)).ok()?;
        read_line().ok()
    });
    send(WorkerMessage::Done(Box::new(out)))
}

fn execute(mut req: Execution, host: impl Fn(Frame) -> Option<String> + 'static) -> Result<Output> {
    let (prefix, rest) = include_str!("bootstrap.js").split_once("/*SCRIPT*/").unwrap();
    let prefix = prefix.replace("/*FETCH*/", include_str!("fetch.js"));
    let (middle, suffix) = rest.split_once("/*TESTS*/").unwrap();
    let js = format!("{prefix}{}{middle}{}{suffix}", req.code, req.tests);
    let db = if let Some(image) = req.pod_db.take() {
        let write = std::mem::take(&mut req.pod_db_write);
        Some(std::rc::Rc::new(std::cell::RefCell::new(pod_db::Database::open(&image, write)?)))
    } else {
        None
    };
    let engine = Runtime::new()?;
    if !req.modules.is_empty() {
        let mut loader = rquickjs::loader::BuiltinLoader::default();
        for (path, source) in std::mem::take(&mut req.modules) {
            loader.add_module(path, source);
        }
        engine.set_loader(Relative, loader);
    }
    engine.set_memory_limit(limits::HEAP);
    engine.set_max_stack_size(limits::STACK);
    let start = Instant::now();
    let paused = std::rc::Rc::new(std::cell::Cell::new(Duration::ZERO));
    let wait = paused.clone();
    let host_wait = paused.clone();
    engine.set_interrupt_handler(Some(Box::new(move || {
        start.elapsed().saturating_sub(wait.get()) > limits::ACTIVE
    })));
    let context = Context::full(&engine)?;
    let result: Result<Output> = context.with(|ctx| {
        ctx.globals().set("snapshot", serde_json::to_string(&req)?)?;
        use base64::{Engine, engine::general_purpose::STANDARD};
        use rquickjs::Function;
        ctx.globals()
            .set("encodeBytes", Function::new(ctx.clone(), |bytes: Vec<u8>| STANDARD.encode(bytes))?)?;
        ctx.globals().set("decodeBytes", Function::new(ctx.clone(), |s: String| STANDARD.decode(s).ok())?)?;
        ctx.globals().set("encodeUtf8", Function::new(ctx.clone(), |s: String| s.into_bytes())?)?;
        ctx.globals().set(
            "decodeUtf8",
            Function::new(ctx.clone(), |bytes: Vec<u8>| String::from_utf8_lossy(&bytes).into_owned())?,
        )?;
        // Compile the inert DOM library only on demand, in the guest's existing budget.
        fn load_projection(ctx: rquickjs::Ctx<'_>) -> rquickjs::Result<Function<'_>> {
            ctx.eval(include_str!("../dom/projection.js"))
        }
        ctx.globals().set("loadProjection", Function::new(ctx.clone(), load_projection)?)?;
        // QuickJS has no event loop. Sleep only this disposable worker, charged to its
        // active budget. Elapsed time includes host calls, unlike the CPU watchdog.
        ctx.globals().set(
            "browserTick",
            Function::new(ctx.clone(), move |delay_ms: u32| {
                if delay_ms > 0 {
                    std::thread::sleep(Duration::from_millis(delay_ms.min(1000).into()));
                }
                start.elapsed().as_millis() as u32
            })?,
        )?;
        if let Some(handle) = db.clone() {
            ctx.globals().set(
                "podSql",
                Function::new(ctx.clone(), move |sql: String, params: String| -> Option<String> {
                    handle.borrow_mut().call(&sql, &params).ok()
                })?,
            )?;
        }
        if req.live {
            let capsule = db.is_some();
            ctx.globals().set(
                "hostCall",
                Function::new(ctx.clone(), move |s: String| -> Option<String> {
                    let begin = Instant::now();
                    if let Err(e) = limits::check("host request bytes", s.len(), limits::IPC) {
                        return Some(serde_json::json!({"error":e.to_string()}).to_string());
                    }
                    let Ok(frame) = serde_json::from_str::<Frame>(&s) else {
                        return Some(r#"{"error":"Invalid host request"}"#.into());
                    };
                    if let Frame::Fetch(request) = &frame
                        && !request.credentials.is_empty()
                    {
                        return Some(r#"{"error":"Host-only credential bindings"}"#.into());
                    }
                    if matches!(frame, Frame::Net(_) | Frame::Permissions(_)) && !capsule {
                        return Some(r#"{"error":"This operation requires a capsule"}"#.into());
                    }
                    let line = host(frame)?;
                    paused.set(paused.get() + begin.elapsed());
                    Some(line)
                })?,
            )?;
        }
        let out = ctx
            .eval::<Promise, _>(js)
            .and_then(|p| p.finish::<String>())
            .catch(&ctx)
            .map_err(|e| anyhow!("{e}"))?;
        limits::check("runtime output bytes", out.len(), limits::OUTPUT)?;
        let mut output: Output = serde_json::from_str(&out)?;
        output.pod_db = match db {
            Some(handle) if output.error.is_none() && output.tests.iter().all(|t| t.error.is_none()) => {
                handle.borrow_mut().finish()?
            }
            _ => None,
        };
        Ok(output)
    });
    let active = start.elapsed().saturating_sub(host_wait.get());
    ensure!(
        active <= limits::ACTIVE,
        "JavaScript interrupted: active_ms={} limit_ms={} host_wait_ms={}",
        active.as_millis(),
        limits::ACTIVE.as_millis(),
        host_wait.get().as_millis()
    );
    // Sample outside Context::with (it holds the engine lock). This is not a peak.
    let annotate = |error: String| {
        let lower = error.to_ascii_lowercase();
        if lower.contains("out of memory") || lower.contains("allocation failed") {
            format!(
                "QuickJS heap: allocated_after_error_bytes={} limit_bytes={}; {error}",
                engine.memory_usage().malloc_size,
                limits::HEAP
            )
        } else if lower.contains("stack overflow") || lower.contains("maximum call stack") {
            format!("QuickJS stack: limit_bytes={}; {error}", limits::STACK)
        } else {
            error
        }
    };
    let mut output = result.map_err(|err| anyhow!(annotate(err.to_string())))?;
    output.error = output.error.map(annotate);
    Ok(output)
}

pub fn run(req: Execution, host: impl Fn(Frame) -> Option<String> + 'static) -> Output {
    execute(req, host).unwrap_or_else(|err| Output {
        pod_db: None,
        log: String::new(),
        tests: vec![],
        trace: vec![],
        error: Some(err.to_string()),
        result: serde_json::Value::Null,
        binary_files: Default::default(),
        files: Default::default(),
        storage: Default::default(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn manifest_limits_guest_apis_in_live_and_mock_runs() -> Result<()> {
        for live in [false, true] {
            let input = json!({"live":live, "bindings":{
                "search":false,"call":true,"document":false,"fetch":false,"read":true,"write":false
            },"code":r#"
                return [Object.keys(tools), Object.keys(files), typeof browser, typeof fetch];
            "#});
            let out = run(serde_json::from_value(input)?, |_| panic!("unexpected host call"));
            assert_eq!(out.error, None);
            assert_eq!(out.result, json!([["call"], ["readText", "read"], "undefined", "undefined"]));
        }
        Ok(())
    }

    #[test]
    fn browser_page_keeps_its_target_and_uses_individual_tools() -> Result<()> {
        let req = json!({"live":true,"code":r#"
            const opts = {profile:'p', tab:'t', url:'https://example.org'};
            const page = await browser.open(opts);
            opts.profile = opts.tab = 'other';
            const button = (await page.document(opts)).querySelector('button');
            await page.click.call(opts, button.ref);
            await page.type(2, 'text');
            await page.press('Enter');
            await page.select(3, 'Blue');
            await page.fillSecret({...opts, ref:4, credential:'login'});
            return [page.openingSnapshot, await page.snapshot(),
                    await page.snapshot({...opts, format:'dom'}), await page.close()];
        "#});
        let expected = [
            ("browser_open", json!({"url":"https://example.org"})),
            ("browser_snapshot", json!({"document":true})),
            ("browser_click", json!({"ref":1})),
            ("browser_type", json!({"ref":2,"text":"text"})),
            ("browser_press", json!({"key":"Enter"})),
            ("browser_select", json!({"ref":3,"value":"Blue"})),
            ("browser_fill_secret", json!({"ref":4,"secret":"login","field":"password"})),
            ("browser_snapshot", json!({"format":"text"})),
            ("browser_snapshot", json!({"format":"dom"})),
            ("browser_close", json!({})),
        ]
        .into_iter();
        let expected = std::cell::RefCell::new(expected);
        let out = run(serde_json::from_value(req)?, move |frame| {
            let Frame::Tool { name, arguments } = frame else { panic!("expected tool") };
            let (tool, mut args) = expected.borrow_mut().next().unwrap();
            args["profile"] = json!("p");
            args["tab"] = json!("t");
            assert_eq!(name, tool);
            assert_eq!(arguments, args);
            let value = if arguments["document"] == true {
                json!([[-1, "html", null, null], [0, "button", null, 1]])
            } else {
                json!(name)
            };
            Some(json!({"value":value}).to_string())
        });
        assert_eq!(out.error, None);
        assert_eq!(
            out.result,
            json!(["browser_open", "browser_snapshot", "browser_snapshot", "browser_close"])
        );
        Ok(())
    }

    #[test]
    fn browser_page_reads_first_match_and_collects_links_in_document_order() -> Result<()> {
        let rows = json!([
            [-1,"html",null,1], [0,"nav",null,2], [1,"a",null,3,{"href":"https://a.test/"}],
            [2,"#text"," A ",null], [1,"a",null,4], [0,"a",null,5,{"href":"https://b.test/"}]
        ]);
        let req = json!({"tool_results":{"browser_snapshot":vec![rows; 9]},"code":r#"
            const p = browser.page({profile:'p'});
            return [await p.text('a'), await p.text('aside'), await p.exists('a'),
                    await p.exists('aside'), await p.attribute('a','href'), await p.attribute('a','id'),
                    await p.links(), await p.links('nav, nav a'), await p.links('aside')];
        "#});
        let out = run(serde_json::from_value(req)?, |_| panic!("unexpected host call"));
        assert_eq!(out.error, None);
        let a = json!({"text":"A","href":"https://a.test/","ref":3});
        let b = json!({"text":"","href":"https://b.test/","ref":5});
        assert_eq!(out.result, json!(["A", null, true, false, "https://a.test/", null, [a, b], [a], []]));
        assert_eq!(out.trace, vec!["tool browser_snapshot"; 9]);
        Ok(())
    }

    #[test]
    fn browser_page_resolves_only_unique_selectors_and_current_elements() -> Result<()> {
        let req = json!({"live":true,"code":r#"
            const p = browser.page({profile:'p'}), other = browser.page({profile:'p'});
            async function reject(ref) {
                try { await p.click(ref); } catch { return; }
                throw Error('accepted invalid ref');
            }
            for (const bad of [0, -1, 1.5, Infinity, null, {}, '', 'missing', 'input']) await reject(bad);
            const old = await p.waitFor('button');
            const foreign = (await other.document()).querySelector('button');
            await reject(foreign);
            const doc = await p.document(), button = doc.querySelector('button');
            for (const bad of [old, {ref:1,ownerDocument:doc}, Object.create(button)]) await reject(bad);
            await p.click(button);
            await reject(button);
            await p.type('input.user', 'text');
            await p.select(await p.waitFor('select'), 'Blue');
            return await p.fillSecret({profile:'other',ref:'input.password',credential:'login'});
        "#});
        let out = run(serde_json::from_value(req)?, |frame| {
            let Frame::Tool { name, mut arguments } = frame else { panic!("expected tool") };
            assert_eq!(arguments["profile"], "p");
            assert_eq!(arguments["tab"], "main");
            let value = match name.as_str() {
                "browser_snapshot" => {
                    assert_eq!(arguments["document"], true);
                    json!([[-1,"html",null,9],[0,"button",null,1],[0,"input",null,2,{"class":"user"}],
                           [0,"select",null,3],[0,"input",null,4,{"class":"password"}]])
                }
                _ => arguments.take(),
            };
            Some(json!({"value":value}).to_string())
        });
        assert_eq!(out.error, None);
        assert_eq!(
            out.result,
            json!({"profile":"p","tab":"main","ref":4,"secret":"login","field":"password"})
        );
        let mut expected = vec!["tool browser_snapshot"; 5];
        expected.extend([
            "tool browser_click",
            "tool browser_snapshot",
            "tool browser_type",
            "tool browser_snapshot",
            "tool browser_select",
            "tool browser_snapshot",
            "tool browser_fill_secret",
        ]);
        assert_eq!(out.trace, expected);
        Ok(())
    }

    fn scoped_snapshot() -> serde_json::Value {
        json!([
            {"type":"document","id":"top","hostRef":null,"parent":null,"readable":true,
             "rows":[[-1,"html",null,1],[0,"iframe",null,2,{"id":"app"}],[0,"iframe",null,3],
                     [0,"a",null,4,{"href":"outer"}]]},
            {"type":"frame","id":"blocked","hostRef":3,"parent":0,"readable":false,
             "rows":[[-1,"aside",null,5]]},
            {"type":"frame","id":"app","hostRef":2,"parent":0,"readable":true,
             "rows":[[-1,"html",null,6],[0,"x-panel",null,7]]},
            {"type":"shadow","id":"panel","hostRef":7,"parent":2,"readable":true,
             "rows":[[-1,"section",null,8],[0,"a",null,9,{"href":"inner"}],[1,"#text"," Go ",null],
                     [0,"input",null,10],[0,"select",null,11],[0,"input",null,12]]}
        ])
    }

    #[test]
    fn browser_scopes_keep_documents_and_actions_separate() -> Result<()> {
        let req = json!({"live":true,"code":r#"
            const p = browser.page({profile:'p',tab:'t'}), deep = {deep:true};
            const f = await p.frame('#app'), s = await f.shadow('x-panel');
            const meta = await p.scopes(), nested = await f.scopes();
            if (meta.some(x => 'rows' in x) || meta[1].readable || nested.length !== 2 ||
                nested[0].parent !== null || nested[1].parent !== 0) throw Error('bad metadata');
            for (const key of ['snapshot','press','fillSecret','close']) if (key in s) throw Error(key);
            const result = [await f.exists('a'), await f.text('a',deep), await p.exists('aside',deep),
                await f.attribute('a','href',deep), (await p.links(deep)).map(l => l.ref),
                (await f.links('section',deep))[0].ref, await p.exists('iframe a',deep)];
            const link = await f.waitFor('a', {...deep, timeoutMs:0});
            const local = (await s.document()).querySelector('a');
            for (const bad of [() => p.frame('iframe'), () => p.frame('iframe:last-of-type'),
                () => s.click(link), () => s.click({ref:9}), () => s.click(0)]) {
                try { await bad(); } catch { continue; }
                throw Error('accepted invalid target');
            }
            await s.click(local);
            for (const bad of [local, 4, 'input', 'missing']) {
                try { await s.click(bad); } catch { continue; }
                throw Error('accepted stale, foreign or ambiguous ref');
            }
            await s.type('input:first-of-type','abc');
            await s.select(11,'Blue');
            return result;
        "#});
        let out = run(serde_json::from_value(req)?, |frame| {
            let Frame::Tool { name, arguments } = frame else { panic!("expected tool") };
            assert_eq!(arguments["profile"], "p");
            assert_eq!(arguments["tab"], "t");
            if name == "browser_snapshot" {
                assert_eq!(arguments, json!({"profile":"p","tab":"t","document":true,"scopes":true}));
                return Some(json!({"value":scoped_snapshot()}).to_string());
            }
            match name.as_str() {
                "browser_click" => assert_eq!(arguments["ref"], 9),
                "browser_type" => assert_eq!(arguments["ref"], 10),
                "browser_select" => assert_eq!(arguments["ref"], 11),
                _ => panic!("unexpected action"),
            }
            Some(json!({"value":true}).to_string())
        });
        assert_eq!(out.error, None);
        assert_eq!(out.result, json!([false, "Go", false, "inner", [4, 9], 9, false]));
        assert_eq!(
            out.trace
                .iter()
                .map(String::as_str)
                .filter(|t| *t != "tool browser_snapshot")
                .collect::<Vec<_>>(),
            ["tool browser_click", "tool browser_type", "tool browser_select"]
        );
        Ok(())
    }

    #[test]
    fn browser_scope_rejects_replaced_document_even_with_same_refs() -> Result<()> {
        let before = scoped_snapshot();
        let mut after = before.clone();
        after[2]["id"] = json!("replacement");
        let req = json!({"tool_results":{"browser_snapshot":[before,before,after,after]},"code":r#"
            const f = await browser.page({profile:'p'}).frame('#app');
            const host = (await f.document()).querySelector('x-panel');
            for (const op of [() => f.click(host), () => f.text('x-panel')]) {
                try { await op(); } catch (e) { if (e.message.includes('stale')) continue; throw e; }
                throw Error('accepted replacement');
            }
        "#});
        let out = run(serde_json::from_value(req)?, |_| panic!("unexpected host call"));
        assert_eq!(out.error, None);
        assert_eq!(out.trace, vec!["tool browser_snapshot"; 4]);
        Ok(())
    }

    #[test]
    fn browser_scope_propagates_action_denial_without_retry() -> Result<()> {
        let req = json!({"live":true,"code":r#"
            const f = await browser.page({profile:'p'}).frame('#app');
            return await f.click('x-panel');
        "#});
        let out = run(serde_json::from_value(req)?, |frame| {
            let Frame::Tool { name, arguments } = frame else { panic!("expected tool") };
            if name == "browser_snapshot" {
                return Some(json!({"value":scoped_snapshot()}).to_string());
            }
            assert_eq!(name, "browser_click");
            assert_eq!(arguments, json!({"profile":"p","tab":"main","ref":7}));
            Some(json!({"error":"denied"}).to_string())
        });
        assert!(out.error.unwrap().contains("denied"));
        assert_eq!(out.trace, vec!["tool browser_snapshot", "tool browser_snapshot", "tool browser_click"]);
        Ok(())
    }

    #[test]
    fn browser_wait_reads_fresh_documents_and_never_acts() -> Result<()> {
        let empty = json!([[-1, "html", null, null]]);
        let ready = json!([[-1, "html", null, null], [0, "button", null, 7]]);
        let req = json!({"tool_results":{"browser_snapshot":[empty,ready,empty]},"code":r#"
            const page = browser.page({profile:'p'});
            const button = await page.waitFor('button');
            const missing = await page.waitFor('button', {timeoutMs:0});
            return [button.ref, missing];
        "#});
        let out = run(serde_json::from_value(req)?, |_| panic!("unexpected host call"));
        assert_eq!(out.error, None);
        assert_eq!(out.result, json!([7, null]));
        assert_eq!(out.trace, vec!["tool browser_snapshot"; 3]);
        Ok(())
    }

    #[test]
    fn browser_wait_rejects_invalid_timeouts_and_stops_on_denial() -> Result<()> {
        let req = json!({"live":true,"code":r#"
            const page = browser.page({profile:'p'});
            for (const timeoutMs of [-1, 10001, NaN, Infinity, '1', 0.5]) {
                try { await page.waitFor('input', {timeoutMs}); }
                catch (e) { if (e instanceof RangeError) continue; throw e; }
                throw Error('accepted invalid timeout');
            }
            return await page.waitFor('input');
        "#});
        let out = run(serde_json::from_value(req)?, |frame| {
            let Frame::Tool { name, arguments } = frame else { panic!("expected tool") };
            assert_eq!(name, "browser_snapshot");
            assert_eq!(arguments, json!({"profile":"p","tab":"main","document":true}));
            Some(json!({"error":"denied"}).to_string())
        });
        assert!(out.error.unwrap().contains("denied"));
        assert_eq!(out.trace, vec!["tool browser_snapshot"]);
        Ok(())
    }

    #[test]
    fn detached_document() -> Result<()> {
        let rows = json!([
            [-1, "html", null, null],
            [0, "body", null, null],
            [1, "article", null, null,{"id":"item","class":"product"}],
            [2, "button", null, 42],
            [3, "#text", "<script>bad()</script>", null]
        ]);
        let input = json!({"tool_results":{"browser_snapshot":[rows,rows]},"code":r#"
            const doc = await browser.document();
            const [button] = doc.querySelectorAll('#item.product > button');
            const parent = button.closest('article');
            button.remove();
            const fresh = await browser.document();
            return [button.ref, button.textContent, parent.children.length, fresh.body.querySelector('button').ref,
                    fresh.querySelector('script'), typeof fresh.defaultView.fetch,typeof fresh.defaultView.localStorage];
        "#});
        let out = run(serde_json::from_value(input)?, |_| panic!("unexpected host call"));
        assert_eq!(out.error, None);
        assert_eq!(out.result, json!([42, "<script>bad()</script>", 0, 42, null, "undefined", "undefined"]));
        Ok(())
    }

    #[test]
    fn model_sees_refs_and_detached_action_errors() -> Result<()> {
        let rows = json!([[-1,"html",null,1],[0,"body",null,2],[1,"article",null,7,{"class":"card"}],
          [2,"button",null,44],[3,"#text","<Pick>",null],[2,"input",null,58],[2,"select",null,59,{"selected":"Two"}]]);
        let req = json!({"tool_results":{"browser_snapshot":[rows]},"code":r#"
            const doc=await browser.document(), button=doc.querySelector('button'), input=doc.querySelector('input');
            const errors=[];
            try { button.click() } catch(e) { errors.push(e.message) }
            try { input.value='ordinary' } catch(e) { errors.push(e.message) }
            const select=doc.querySelector('select');
            try { select.value='One' } catch(e) { errors.push(e.message) }
            return {doc,button,errors,form:input.value,choice:[select.value,select.getAttribute('selected')]};
        "#});
        let out = run(serde_json::from_value(req)?, |_| panic!("must not call browser"));
        assert_eq!(out.error, None);
        let result = out.result;
        assert_eq!(result["doc"]["nodes"][2]["attributes"]["class"], "card");
        assert_eq!(result["doc"]["nodes"][3], json!({"parent":2,"tag":"button","ref":44}));
        assert_eq!(result["doc"]["nodes"][4], json!({"parent":3,"text":"<Pick>"}));
        assert_eq!(result["button"], json!({"tag":"button","ref":44,"attributes":{},"text":"<Pick>"}));
        assert_eq!(result["form"], "");
        assert!(result["errors"][0].as_str().unwrap().contains("browser_click with {ref:44}"));
        assert!(result["errors"][1].as_str().unwrap().contains("browser_type with {ref:58"));
        assert!(result["errors"][2].as_str().unwrap().contains("browser_select with {ref:59,value}"));
        assert_eq!(result["choice"], json!(["", "Two"]));
        Ok(())
    }

    #[test]
    fn only_parent_can_authorize_sql_writes() -> Result<()> {
        let mut input = json!({
            "pod_db": "",
            "args": {"http":{"method":"POST"}, "fields":{"submit":true}, "pod_db_write":true},
            "code": "podSql('CREATE TABLE t(n)', '[]');"
        });
        let invoke =
            |v| -> Result<Output> { Ok(run(serde_json::from_value(v)?, |_| panic!("unexpected host call"))) };
        let denied = invoke(input.clone())?;
        assert!(denied.error.is_some() && denied.pod_db.is_none());
        input["args"] = json!({"http":{"method":"GET"}});
        input["pod_db_write"] = json!(true);
        for live in [false, true] {
            input["live"] = json!(live);
            let allowed = invoke(input.clone())?;
            assert!(allowed.error.is_none() && allowed.pod_db.is_some());
        }
        input["tests"] = json!("test('fails', () => assert(false));");
        let failed = invoke(input)?;
        assert!(failed.tests[0].error.is_some() && failed.pod_db.is_none());
        Ok(())
    }
}
