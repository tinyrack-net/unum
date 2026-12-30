//! The one loop between a live worker and its authorizing parent. Chat, schedules,
//! refreshes and capsule views share it, including budgets and deadlines. A host
//! only decides whether a call may happen and performs it.
use super::{Worker, limits};
use anyhow::Result;
use futures::future::BoxFuture;
use serde_json::{Value, json};
use unum_proto::runtime::{Execution, Frame, Output, WorkerMessage};

const DATA_CALLS: usize = 64;

#[derive(Default)]
pub(crate) struct Budget {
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

pub(super) enum Reply {
    /// JSON or plain text from a tool or search, counted against the budget.
    Tool(String),
    /// A file or fetch response with its own size limits.
    Data(Value),
}

pub(super) trait Host: Send {
    /// Nested capsules must return the budget of the outermost run.
    fn budget(&mut self) -> &mut Budget;
    /// Authorize this exact call against current state, then perform it.
    fn call(&mut self, frame: Frame) -> BoxFuture<'_, Result<Reply>>;
}

async fn answer(host: &mut impl Host, frame: Frame, data_calls: &mut usize) -> Result<Value> {
    match &frame {
        Frame::Search(query) | Frame::Permissions(query) | Frame::Net(query) => {
            host.budget().charge(query.to_string().len())?
        }
        Frame::Tool { arguments, .. } => host.budget().charge(arguments.to_string().len())?,
        Frame::Read { .. } | Frame::CapsuleFetch { .. } | Frame::Fetch(_) => {
            *data_calls += 1;
            limits::check("file/fetch calls", *data_calls, DATA_CALLS)?;
        }
    }
    Ok(match host.call(frame).await? {
        Reply::Data(value) => value,
        Reply::Tool(output) => {
            host.budget().record(output.len())?;
            json!({"value":serde_json::from_str(&output).unwrap_or(Value::String(output))})
        }
    })
}

pub(super) async fn live(host: &mut impl Host, req: Execution) -> Result<Output> {
    let started = std::time::Instant::now();
    tokio::time::timeout(limits::WALL, async {
        let mut worker = Worker::start(req).await?;
        let mut data_calls = 0;
        loop {
            let frame = match worker.next().await? {
                WorkerMessage::Done(out) => return Ok(*out),
                WorkerMessage::Call(frame) => frame,
            };
            let reply = answer(host, frame, &mut data_calls).await?;
            worker.send(serde_json::to_vec(&reply)?).await?;
        }
    })
    .await
    .map_err(|_| limits::timeout("live execution", started, limits::WALL))?
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;

    #[test]
    fn shared_code_budget_boundaries() -> Result<()> {
        let mut budget = Budget::default();
        assert!(
            budget.charge(256 * 1024 + 1).unwrap_err().to_string().contains("actual=262145 limit=262144")
        );
        for _ in 0..256 {
            budget.charge(256 * 1024)?;
        }
        assert!(budget.charge(0).unwrap_err().to_string().contains("actual=257 limit=256"));
        assert!(
            budget
                .record(8 * limits::MIB + 1)
                .unwrap_err()
                .to_string()
                .contains("actual=8388609 limit=8388608")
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

    /// Runs the same boundary checks against any host.
    pub(in crate::runtime) async fn assert_limits(host: &mut impl Host, allowed: impl Fn() -> Frame) {
        let mut data = 0;
        let big = Frame::Search(json!({"query":"x".repeat(limits::TOOL_ARGS)}));
        let error = answer(host, big, &mut data).await.unwrap_err().to_string();
        assert!(error.contains("tool argument bytes"), "{error}");
        for _ in 0..limits::TOOL_CALLS {
            answer(host, allowed(), &mut data).await.unwrap();
        }
        let error = answer(host, allowed(), &mut data).await.unwrap_err().to_string();
        assert!(error.contains("actual=257 limit=256"), "{error}");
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
    async fn every_host_gets_the_shared_limits() -> Result<()> {
        assert_limits(&mut Echo(Budget::default()), || Frame::Search(json!({}))).await;
        let mut host = Echo(Budget::default());
        let read = || Frame::Read { name: "a".into(), offset: 0, length: 1 };
        let mut data = 0;
        for _ in 0..DATA_CALLS {
            answer(&mut host, read(), &mut data).await?;
        }
        assert!(answer(&mut host, read(), &mut data).await.is_err());
        assert_eq!(answer(&mut host, Frame::Search(json!({})), &mut data).await?["value"], "plain text");
        Ok(())
    }
}
