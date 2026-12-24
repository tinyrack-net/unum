//! Only copy model history into a fresh ephemeral child. Approvals, pending
//! requests, stop signals, tool handles and system instructions never transfer.
use super::*;

impl Conversation {
    pub(crate) fn worker_history(&self) -> (String, Vec<Message>) {
        self.with(|st| {
            let (offset, summary) = st.handoff();
            (summary, st.stored.history[offset - st.persisted.history_base..].to_vec())
        })
    }

    pub(crate) fn continued_child(&self, (summary, history): (String, Vec<Message>), task: String) -> Self {
        let child = self.child(task);
        child.with(|st| {
            let next = std::mem::replace(&mut st.stored.history, history);
            st.stored
                .close_missing_calls("Worker stopped. Outcome unknown; check side effects before retrying.");
            st.stored.history.extend(next);
            st.persisted.handoff = Some((0, summary));
        });
        child
    }
}
