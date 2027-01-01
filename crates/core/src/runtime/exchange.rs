//! The one loop between a live worker and its authorizing parent. Chat, schedules,
//! refreshes and capsule views share it, including budgets and deadlines. A host
//! only decides whether a call may happen and performs it.
use super::{Control, Worker, limits};
use anyhow::Result;
use futures::future::BoxFuture;
use serde_json::{Value, json};
use std::{sync::Arc, time::Duration};
use unum_proto::runtime::{Execution, Frame, Output, WorkerMessage};
use unum_proto::runtime::{ResourcePolicy, RuntimeFault};

#[derive(Default)]
pub(crate) struct Budget {
    control: Arc<Control>,
    policy: ResourcePolicy,
    calls: usize,
    bytes: usize,
}
impl Budget {
    pub(crate) fn new(control: Arc<Control>) -> Self {
        Self { policy: control.policy(), control, calls: 0, bytes: 0 }
    }
    pub(super) fn policy(&self) -> ResourcePolicy {
        self.policy
    }
    fn check(code: &str, actual: usize, limit: u64, unit: &str) -> Result<()> {
        if limit > 0 && actual as u64 > limit {
            return Err(RuntimeFault {
                code: code.into(),
                actual: Some(actual as u64),
                limit: Some(limit),
                unit: Some(unit.into()),
            }
            .into());
        }
        Ok(())
    }
    fn charge(&mut self, args: usize) -> Result<()> {
        Self::check("TOOL_CALL_LIMIT", self.calls + 1, self.policy.tool_calls, "calls")?;
        Self::check("TOOL_ARGUMENT_LIMIT", args, limits::TOOL_ARGS as u64, "bytes")?;
        self.calls += 1;
        Ok(())
    }
    fn record(&mut self, size: usize) -> Result<()> {
        Self::check(
            "TOOL_RESPONSE_LIMIT",
            size,
            self.policy.tool_response_mib * limits::MIB as u64,
            "bytes",
        )?;
        Self::check(
            "TOOL_TOTAL_LIMIT",
            self.bytes + size,
            self.policy.tool_total_mib * limits::MIB as u64,
            "bytes",
        )?;
        self.bytes += size;
        Ok(())
    }
}

#[derive(Debug)]
pub(super) enum Reply {
    Binary(axum::body::Bytes),
    /// JSON or plain text from a tool or search, counted against the budget.
    Tool(String),
    /// Control reply, including buffered Fetch and terminal stream messages.
    Data(Value),
}

pub(super) trait Host: Send {
    /// Nested capsules must return the budget of the outermost run.
    fn budget(&mut self) -> &mut Budget;
    fn streams(&mut self) -> Option<&mut super::streams::Streams> {
        None
    }
    /// Authorize this exact call against current state, then perform it.
    fn call(&mut self, frame: Frame) -> BoxFuture<'_, Result<Reply>>;
}

async fn answer(host: &mut impl Host, frame: Frame, data_calls: &mut usize) -> Result<Reply> {
    match &frame {
        Frame::Db(_) => {}
        Frame::Search(query) | Frame::Permissions(query) | Frame::Net(query) => {
            host.budget().charge(query.to_string().len())?
        }
        Frame::Tool { arguments, .. } => host.budget().charge(arguments.to_string().len())?,
        // Pulls consume an existing response; charge only the opening request.
        Frame::ViewBody { .. } | Frame::Body { .. } | Frame::Push { .. } | Frame::Finish { .. } => {}
        Frame::Read { .. } | Frame::FileOpen { .. } | Frame::FileSave { .. } | Frame::Fetch(_) => {
            *data_calls += 1;
            Budget::check("DATA_CALL_LIMIT", *data_calls, host.budget().policy.data_calls, "calls")?;
        }
    }
    Ok(match host.call(frame).await? {
        payload @ (Reply::Data(_) | Reply::Binary(_)) => payload,
        Reply::Tool(output) => {
            host.budget().record(output.len())?;
            Reply::Data(json!({"value":serde_json::from_str(&output).unwrap_or(Value::String(output))}))
        }
    })
}

pub(super) async fn live(host: &mut impl Host, req: Execution) -> Result<Output> {
    let started = std::time::Instant::now();
    let policy = host.budget().policy;
    let control = host.budget().control.clone();
    let wall = Duration::from_secs(policy.wall_seconds);
    let result: Result<Output> = tokio::time::timeout(wall, async {
        let mut worker = Worker::with_policy(req, &control, policy).await?;
        let mut data_calls = 0;
        let mut request = 0u64;
        loop {
            let frame = match worker.next().await? {
                WorkerMessage::Done(out) => {
                    if let Some(streams) = host.streams() {
                        streams.ensure_finished()?;
                    }
                    return Ok(*out);
                }
                WorkerMessage::Call(frame) => frame,
            };
            request =
                request.checked_add(1).ok_or_else(|| anyhow::anyhow!("worker request sequence exhausted"))?;
            if let Some(data) = worker.take_push() {
                let streams = host.streams().ok_or_else(|| anyhow::anyhow!("no push destination"))?;
                streams.pushed = Some(data);
            }
            let route = frame.binary_reply();
            match answer(host, frame, &mut data_calls).await? {
                Reply::Data(value) => worker.send(serde_json::to_vec(&value)?).await?,
                Reply::Binary(bytes) => {
                    let (stream, limit) = route.ok_or_else(|| anyhow::anyhow!("unexpected binary reply"))?;
                    anyhow::ensure!(bytes.len() <= limit, "oversized binary reply");
                    worker.send_bytes(request, stream, &bytes).await?;
                }
                Reply::Tool(_) => unreachable!("answer normalizes tool replies"),
            }
        }
    })
    .await
    .unwrap_or_else(|_| {
        Err(RuntimeFault {
            code: "RUNTIME_WALL_TIMEOUT".into(),
            actual: Some(started.elapsed().as_millis() as u64),
            limit: Some(wall.as_millis() as u64),
            unit: Some("ms".into()),
        }
        .into())
    });
    // Once dispatch starts, timeout/IPC failure cannot prove that the
    // upstream had no effect. Preserve both the original cause and the fence.
    let result = result.map_err(|e| {
        if host.streams().is_some_and(|s| s.external_write)
            && !e.is::<super::UnknownWrite>()
            && e.downcast_ref::<RuntimeFault>().is_some_and(|f| {
                matches!(
                    f.code.as_str(),
                    "RUNTIME_WALL_TIMEOUT"
                        | "RUNTIME_TIMEOUT"
                        | "WORKER_TIMEOUT"
                        | "WORKER_TRANSFER_FAILED"
                        | "WORKER_PROTOCOL_ERROR"
                )
            })
        {
            e.context(super::UnknownWrite)
        } else {
            e
        }
    });
    if let Err(e) = &result
        && let Some(f) = e.downcast_ref::<RuntimeFault>()
        && f.code != "RUNTIME_BUSY"
        && !f.code.starts_with("WORKER_")
    {
        control.report(f);
    }
    result
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;

    #[test]
    fn shared_code_budget_boundaries() -> Result<()> {
        let mut budget = Budget::default();
        let verify = |e: anyhow::Error, code: &str, limit: u64| {
            let f = e.downcast_ref::<RuntimeFault>().unwrap();
            assert_eq!(f.code, code);
            assert_eq!(f.actual, Some(limit + 1));
            assert_eq!(f.limit, Some(limit));
        };
        verify(budget.charge(256 * 1024 + 1).unwrap_err(), "TOOL_ARGUMENT_LIMIT", 262144);
        for _ in 0..256 {
            budget.charge(256 * 1024)?;
        }
        verify(budget.charge(0).unwrap_err(), "TOOL_CALL_LIMIT", 256);
        verify(budget.record(8 * limits::MIB + 1).unwrap_err(), "TOOL_RESPONSE_LIMIT", 8388608);
        for _ in 0..8 {
            budget.record(8 * limits::MIB)?;
        }
        verify(budget.record(1).unwrap_err(), "TOOL_TOTAL_LIMIT", 67108864);
        let mut budget = Budget::default();
        budget.policy.tool_response_mib = 1;
        budget.policy.tool_total_mib = 2;
        verify(budget.record(limits::MIB + 1).unwrap_err(), "TOOL_RESPONSE_LIMIT", 1048576);
        budget.record(limits::MIB)?;
        budget.record(limits::MIB)?;
        verify(budget.record(1).unwrap_err(), "TOOL_TOTAL_LIMIT", 2097152);
        Ok(())
    }

    /// Runs the same boundary checks against any host.
    pub(in crate::runtime) async fn assert_limits(host: &mut impl Host, allowed: impl Fn() -> Frame) {
        let mut data = 0;
        let big = Frame::Search(json!({"query":"x".repeat(limits::TOOL_ARGS)}));
        let error = answer(host, big, &mut data).await.unwrap_err().to_string();
        assert!(error.contains("TOOL_ARGUMENT_LIMIT"), "{error}");
        for _ in 0..ResourcePolicy::default().tool_calls {
            answer(host, allowed(), &mut data).await.unwrap();
        }
        let error = answer(host, allowed(), &mut data).await.unwrap_err().to_string();
        assert!(error.contains("TOOL_CALL_LIMIT"), "{error}");
    }

    struct Echo(Budget);
    impl Host for Echo {
        fn budget(&mut self) -> &mut Budget {
            &mut self.0
        }
        fn call(&mut self, frame: Frame) -> BoxFuture<'_, Result<Reply>> {
            Box::pin(async move {
                Ok(match frame {
                    Frame::Read { .. } => Reply::Data(Value::Null),
                    _ => Reply::Tool("plain text".into()),
                })
            })
        }
    }

    #[tokio::test]
    async fn real_worker_mixes_multipart_bytes_and_control_without_extra_charges() -> Result<()> {
        struct Files(Budget);
        impl Host for Files {
            fn budget(&mut self) -> &mut Budget {
                &mut self.0
            }
            fn call(&mut self, frame: Frame) -> BoxFuture<'_, Result<Reply>> {
                Box::pin(async move {
                    Ok(match frame {
                        Frame::Read { length, .. } => {
                            Reply::Binary((0..length).map(|n| n as u8).collect::<Vec<_>>().into())
                        }
                        Frame::Search(_) => Reply::Tool("ok".into()),
                        _ => panic!("unexpected frame"),
                    })
                })
            }
        }
        let mut host = Files(Budget::default());
        host.0.policy.data_calls = 2;
        let input = serde_json::from_value(
            json!({"live":true,"args":{"size":unum_proto::runtime::FILE_READ_BYTES},"code":r#"
            const a=await files.read('fixture',0,args.size);
            const tag=await tools.search({});
            const empty=await files.read('fixture',0,0);
            return [a.length,a[0],a[10],a[a.length-1],tag,empty.length];
        "#}),
        )?;
        let out = live(&mut host, input).await?;
        assert_eq!(
            out.result,
            json!([unum_proto::runtime::FILE_READ_BYTES, 0, 10, 255, "ok", 0]),
            "{:?}",
            out.error
        );
        assert_eq!(host.0.calls, 1);
        Ok(())
    }

    #[tokio::test]
    async fn host_denial_aborts_wait_before_js_can_resume() -> Result<()> {
        // Exercise the child and IPC loop: a host Err is not a catchable JSON error reply.
        struct Deny(Budget);
        impl Host for Deny {
            fn budget(&mut self) -> &mut Budget {
                &mut self.0
            }
            fn call(&mut self, frame: Frame) -> BoxFuture<'_, Result<Reply>> {
                let Frame::Tool { name, arguments } = frame else { panic!("expected tool") };
                assert_eq!(name, "browser_snapshot");
                assert_eq!(arguments, json!({"profile":"p","tab":"main","document":true}));
                Box::pin(async { anyhow::bail!("snapshot denied by host") })
            }
        }

        let req = serde_json::from_value(json!({"live":true,"code":r#"
            const page = browser.page({profile:'p'});
            try { await page.waitFor('input'); } catch (_) {}
            await tools.call('after_denial', {});
            return 'resumed';
        "#}))?;
        let mut host = Deny(Budget::default());
        let error = live(&mut host, req).await.unwrap_err();
        assert_eq!(error.to_string(), "snapshot denied by host");
        assert_eq!(host.0.calls, 1, "no polling retry or follow-up call");
        Ok(())
    }

    #[tokio::test]
    async fn new_runs_pick_up_policy_without_changing_inflight_budgets() -> Result<()> {
        let control = Arc::new(Control::default());
        control.apply(1, ResourcePolicy { tool_calls: 1, data_calls: 1, ..Default::default() });
        let mut host = Echo(Budget::new(control.clone()));
        control.apply(2, ResourcePolicy { tool_calls: 0, data_calls: 0, ..Default::default() });
        let req = || {
            serde_json::from_value(
                json!({"code":"await tools.search({});await tools.search({});return 1", "live":true}),
            )
            .unwrap()
        };
        let e = live(&mut host, req()).await.unwrap_err();
        assert_eq!(e.downcast_ref::<RuntimeFault>().unwrap().code, "TOOL_CALL_LIMIT");
        assert_eq!(control.recent()[0].actual, Some(2));
        let mut next = Echo(Budget::new(control.clone()));
        assert_eq!(live(&mut next, req()).await?.result, 1);
        let read = || Frame::Read { name: "a".into(), offset: 0, length: 1 };
        let mut n = 0;
        answer(&mut host, read(), &mut n).await?;
        assert_eq!(
            answer(&mut host, read(), &mut n).await.unwrap_err().downcast_ref::<RuntimeFault>().unwrap().code,
            "DATA_CALL_LIMIT"
        );
        answer(&mut next, read(), &mut n).await?;
        Ok(())
    }
    #[tokio::test]
    async fn every_host_gets_the_shared_limits() -> Result<()> {
        assert_limits(&mut Echo(Budget::default()), || Frame::Search(json!({}))).await;
        let mut host = Echo(Budget::default());
        let read = || Frame::Read { name: "a".into(), offset: 0, length: 1 };
        let mut data = 0;
        host.0.policy.data_calls = 64;
        for _ in 0..64 {
            answer(&mut host, read(), &mut data).await?;
        }
        assert!(answer(&mut host, read(), &mut data).await.is_err());
        let Reply::Data(value) = answer(&mut host, Frame::Search(json!({})), &mut data).await? else {
            panic!()
        };
        assert_eq!(value["value"], "plain text");
        Ok(())
    }
}
