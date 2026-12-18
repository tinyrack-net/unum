//! In-process QuickJS. Each call gets a new engine and only the explicit host bindings.
use anyhow::{Result, anyhow, ensure};
use oxc::{
    allocator::Allocator,
    codegen::Codegen,
    parser::Parser,
    semantic::SemanticBuilder,
    span::SourceType,
    transformer::{TransformOptions, Transformer},
};
use rquickjs::{CatchResultExt, Context, Promise, Runtime};
use std::{
    path::Path,
    time::{Duration, Instant},
};
use unum_proto::runtime::{Execution, Output};

fn compile(source: &str) -> Result<String> {
    let alloc = Allocator::default();
    let parsed = Parser::new(&alloc, source, SourceType::ts()).parse();
    if let Some(d) = parsed.diagnostics.first() {
        let offset = d.labels.first().map(|l| l.offset()).unwrap_or(0);
        let line = source.as_bytes().iter().take(offset as usize).filter(|b| **b == b'\n').count();
        let snippet = source.lines().nth(line).unwrap_or("").chars().take(150).collect::<String>();
        return Err(anyhow!("{d} (combined source line {}): {snippet}", line + 1));
    }
    let mut program = parsed.program;
    let semantic = SemanticBuilder::new().build(&program);
    let transformed = Transformer::new(&alloc, Path::new("script.ts"), &TransformOptions::default())
        .build_with_scoping(semantic.semantic.into_scoping(), &mut program);
    if let Some(d) = transformed.diagnostics.first() {
        return Err(anyhow!("{d}"));
    }
    Ok(Codegen::new().build(&program).code)
}
fn execute(
    req: Execution,
    host: impl Fn(unum_proto::runtime::Frame) -> Option<String> + 'static,
) -> Result<Output> {
    let (prefix, rest) = include_str!("bootstrap.js").split_once("/*SCRIPT*/").unwrap();
    let (middle, suffix) = rest.split_once("/*TESTS*/").unwrap();
    let src = format!("{prefix}{}{middle}{}{suffix}", req.code, req.tests);
    let js = compile(&src)?;
    let engine = Runtime::new()?;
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
        if req.live {
            ctx.globals().set(
                "hostCall",
                Function::new(ctx.clone(), move |s: String| -> Option<String> {
                    let begin = Instant::now();
                    let frame: unum_proto::runtime::Frame = serde_json::from_str(&s).ok()?;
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
        Ok(serde_json::from_str(&out)?)
    })
}

/// Bound concurrency even when the caller disconnects or times out.
pub fn start(
    req: Execution,
    host: impl Fn(unum_proto::runtime::Frame) -> Option<String> + Send + 'static,
) -> Result<tokio::task::JoinHandle<Output>> {
    static SLOTS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(4);
    let permit = SLOTS.try_acquire().map_err(|_| anyhow!("runtime busy"))?;
    Ok(tokio::task::spawn_blocking(move || {
        let _permit = permit;
        run(req, host)
    }))
}

/// Host calls are supplied by env-hub only for live runs.
pub fn run(req: Execution, host: impl Fn(unum_proto::runtime::Frame) -> Option<String> + 'static) -> Output {
    execute(req, host).unwrap_or_else(|err| Output {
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
