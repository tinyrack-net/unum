//! No filesystem, network, module loader or host bindings. The child receives
//! a snapshot and returns a proposal; only core may commit approved outputs.
use agent_proto::runtime::{Execution, Output};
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
    io::{BufRead, Read, Write},
    path::Path,
    time::{Duration, Instant},
};

#[cfg(target_os = "linux")]
fn isolate() -> Result<()> {
    use libc::*;
    use seccompiler::{BpfProgram, SeccompAction, SeccompFilter};
    for (resource, n) in [(RLIMIT_AS, 256 * 1024 * 1024), (RLIMIT_CPU, 3), (RLIMIT_CORE, 0)] {
        // SAFETY: valid limits for this single-use child only.
        ensure!(
            unsafe { setrlimit(resource, &rlimit { rlim_cur: n, rlim_max: n }) } == 0,
            "resource limits unavailable"
        );
    }
    let calls = [
        SYS_read,
        SYS_write,
        SYS_close,
        SYS_brk,
        SYS_mmap,
        SYS_mremap,
        SYS_mprotect,
        SYS_munmap,
        SYS_madvise,
        SYS_futex,
        SYS_clock_gettime,
        SYS_rt_sigreturn,
        SYS_rt_sigprocmask,
        SYS_sigaltstack,
        SYS_exit,
        SYS_exit_group,
        SYS_getrandom,
        SYS_sched_yield,
        SYS_getpid,
        SYS_gettid,
        SYS_writev,
    ];
    let filter: BpfProgram = SeccompFilter::new(
        calls.into_iter().map(|c| (c, vec![])).collect(),
        SeccompAction::Errno(EPERM as u32),
        SeccompAction::Allow,
        std::env::consts::ARCH.try_into()?,
    )?
    .try_into()?;
    seccompiler::apply_filter(&filter)?;
    Ok(())
}
#[cfg(windows)]
fn isolate() -> Result<()> {
    use windows_sys::Win32::{
        Foundation::CloseHandle,
        Security::{GetTokenInformation, TOKEN_QUERY, TokenIsAppContainer},
        System::Threading::{GetCurrentProcess, OpenProcessToken},
    };
    let mut token = std::ptr::null_mut();
    let (mut flag, mut len) = (0u32, 0u32);
    // SAFETY: query our own token into a DWORD and close the owned handle.
    unsafe {
        ensure!(OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) != 0, "token unavailable");
        let ok = GetTokenInformation(token, TokenIsAppContainer, (&raw mut flag).cast(), 4, &mut len);
        CloseHandle(token);
        ensure!(ok != 0 && flag == 1, "AppContainer required");
    }
    Ok(())
}
#[cfg(not(any(target_os = "linux", windows)))]
fn isolate() -> Result<()> {
    anyhow::bail!("OS isolation unavailable on this platform")
}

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
fn execute(req: Execution) -> Result<Output> {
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
                    let frame: agent_proto::runtime::Frame = serde_json::from_str(&s).ok()?;
                    if !matches!(
                        frame,
                        agent_proto::runtime::Frame::Tab { .. }
                            | agent_proto::runtime::Frame::Browser(_)
                            | agent_proto::runtime::Frame::Fetch(_)
                            | agent_proto::runtime::Frame::Read { .. }
                    ) {
                        return None;
                    }
                    println!("{}", serde_json::to_string(&frame).ok()?);
                    std::io::stdout().flush().ok()?;
                    let mut line = String::new();
                    std::io::stdin().lock().take(2 * 1024 * 1024).read_line(&mut line).ok()?;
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
fn main() -> Result<()> {
    isolate()?;
    let mut input = Vec::new();
    std::io::stdin().lock().take(2 * 1024 * 1024 + 2).read_until(b'\n', &mut input)?;
    if input.last() == Some(&b'\n') {
        input.pop();
    }
    ensure!(input.len() <= 2 * 1024 * 1024, "input too large");
    let req: Execution = serde_json::from_slice(&input)?;
    let live = req.live;
    let out = execute(req).unwrap_or_else(|err| Output {
        log: String::new(),
        tests: vec![],
        trace: vec![],
        error: Some(err.to_string()),
        result: serde_json::Value::Null,
        binary_files: Default::default(),
        files: Default::default(),
        storage: Default::default(),
    });
    if live {
        println!("{}", serde_json::to_string(&agent_proto::runtime::Frame::Done(Box::new(out)))?);
    } else {
        println!("{}", serde_json::to_string(&out)?);
    }
    Ok(())
}
