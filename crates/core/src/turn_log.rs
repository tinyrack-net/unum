//! Metadata only. Each foreground turn and inline worker has independent state.
use std::cell::{Cell, RefCell};
use tracing::info;
use unum_proto::client::UsageCall;
use uuid::Uuid;
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Context {
    pub conversation_id: Uuid,
    pub turn_id: Uuid,
    pub step: usize,
    pub trigger: &'static str,
}
tokio::task_local! {
    static TURN: Cell<Context>;
    static CALLS: RefCell<Vec<UsageCall>>;
}
// Same isolation as turn metadata, including nested inline workers. Automatic
// compaction and tool round trips run in this scope; manual compaction has no answer.
pub(crate) fn record_usage(call: UsageCall) {
    let _ = CALLS.try_with(|calls| calls.borrow_mut().push(call));
}
pub(crate) fn take_usage() -> Vec<UsageCall> {
    CALLS.try_with(RefCell::take).unwrap_or_default()
}
pub(crate) fn current() -> Option<Context> {
    TURN.try_with(Cell::get).ok()
}
pub(crate) async fn scope<T>(
    conversation_id: Uuid,
    turn_id: Uuid,
    trigger: &'static str,
    future: impl Future<Output = T>,
) -> T {
    TURN.scope(
        Cell::new(Context { conversation_id, turn_id, step: 0, trigger }),
        CALLS.scope(RefCell::default(), future),
    )
    .await
}
pub(crate) fn step(step: u32, trigger: Option<&'static str>) {
    let _ = TURN.try_with(|cell| {
        let mut c = cell.get();
        c.step = step as usize;
        if let Some(source) = trigger {
            c.trigger = source;
        }
        cell.set(c);
    });
}
pub(crate) fn start() {
    if let Some(Context { conversation_id, turn_id, step, trigger }) = current() {
        info!(event="turn.start",%conversation_id,%turn_id,step,trigger);
    }
}
pub(crate) fn end(reason: &'static str) {
    if let Some(Context { conversation_id, turn_id, step, .. }) = current() {
        info!(event="turn.end",%conversation_id,%turn_id,step,reason);
    }
}
pub(crate) fn tool(name: &str, success: bool) {
    if let Some(Context { conversation_id, turn_id, step, .. }) = current() {
        info!(event="tool.call",%conversation_id,%turn_id,step,name,success);
    }
}
pub(crate) fn goal(conversation_id: Uuid, action: &'static str, reason: &'static str) {
    if let Some(Context { turn_id, step, .. }) = current().filter(|c| c.conversation_id == conversation_id) {
        info!(event="goal.change",%conversation_id,%turn_id,step,action,reason);
    } else {
        info!(event="goal.change",%conversation_id,action,reason);
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn nested_worker_does_not_change_parent_trigger() {
        let id = Uuid::new_v4();
        scope(id, Uuid::new_v4(), "queue", async {
            step(1, None);
            assert_eq!(current().unwrap().trigger, "queue");
            step(2, Some("goal"));
            let parent = current();
            scope(id, Uuid::new_v4(), "subagent", async {
                step(1, None);
                tokio::task::yield_now().await;
                assert_eq!(current().unwrap().trigger, "subagent");
                assert_ne!(current().unwrap().turn_id, parent.unwrap().turn_id);
            })
            .await;
            assert_eq!(current(), parent);
            assert_eq!(parent.unwrap().trigger, "goal");
        })
        .await;
        assert!(current().is_none());
    }
}
