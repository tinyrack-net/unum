//! Single-use JavaScript worker. Only the worker initializes QuickJS.
use anyhow::{Result, anyhow, ensure};
use rquickjs::{CatchResultExt, Context, Promise, Runtime};
use std::{
    io::{BufRead, Read, Write},
    time::{Duration, Instant},
};
use unum_proto::runtime::{Execution, Frame, Output, WorkerMessage};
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
const LIMIT: u64 = 2 * 1024 * 1024;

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
    let req = serde_json::from_str(&read_line()?)?;
    let out = run(req, |frame| {
        send(WorkerMessage::Call(frame)).ok()?;
        read_line().ok()
    });
    send(WorkerMessage::Done(Box::new(out)))
}

fn execute(mut req: Execution, host: impl Fn(Frame) -> Option<String> + 'static) -> Result<Output> {
    let (prefix, rest) = include_str!("bootstrap.js").split_once("/*SCRIPT*/").unwrap();
    let (middle, suffix) = rest.split_once("/*TESTS*/").unwrap();
    let js = format!("{prefix}{}{middle}{}{suffix}", req.code, req.tests);
    let db = if let Some(image) = req.pod_db.take() {
        ensure!(!req.live, "pod DB cannot have live host access");
        let write = req.args.get("http").map_or_else(
            || req.args["fields"].as_object().is_some_and(|v| !v.is_empty()),
            |h| h["method"] == "POST",
        );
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
    engine.set_memory_limit(32 * 1024 * 1024);
    engine.set_max_stack_size(512 * 1024);
    let start = Instant::now();
    let paused = std::rc::Rc::new(std::cell::Cell::new(Duration::ZERO));
    let wait = paused.clone();
    engine.set_interrupt_handler(Some(Box::new(move || {
        start.elapsed().saturating_sub(wait.get()) > Duration::from_secs(2)
    })));
    Context::full(&engine)?.with(|ctx| {
        ctx.globals().set("snapshot", serde_json::to_string(&req)?)?;
        use base64::{Engine, engine::general_purpose::STANDARD};
        use rquickjs::Function;
        ctx.globals()
            .set("encodeBytes", Function::new(ctx.clone(), |bytes: Vec<u8>| STANDARD.encode(bytes))?)?;
        ctx.globals().set("decodeBytes", Function::new(ctx.clone(), |s: String| STANDARD.decode(s).ok())?)?;
        if let Some(handle) = db.clone() {
            ctx.globals().set(
                "podSql",
                Function::new(ctx.clone(), move |sql: String, params: String| -> Option<String> {
                    handle.borrow_mut().call(&sql, &params).ok()
                })?,
            )?;
        }
        if req.live {
            ctx.globals().set(
                "hostCall",
                Function::new(ctx.clone(), move |s: String| -> Option<String> {
                    let begin = Instant::now();
                    let frame: Frame = serde_json::from_str(&s).ok()?;
                    if s.len() > 2 * 1024 * 1024 {
                        return None;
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
        ensure!(out.len() <= 1024 * 1024, "output too large");
        let mut output: Output = serde_json::from_str(&out)?;
        output.pod_db = match db {
            Some(handle) if output.error.is_none() => handle.borrow_mut().finish()?,
            _ => None,
        };
        Ok(output)
    })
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
