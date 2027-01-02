use super::*;

impl Conversation {
    pub(crate) fn skill_in_context(&self, args: &serde_json::Value, output: &str) -> bool {
        self.with(|st| {
            let start = st.handoff().0 - st.persisted.history_base;
            crate::skill_tools::already_loaded(&st.stored.history[start..], args, output)
        })
    }

    #[cfg(test)]
    pub(crate) fn active_history(&self) -> (usize, String, Vec<Message>) {
        self.with(|st| {
            let (offset, summary) = st.handoff();
            (offset, summary, st.stored.history[offset - st.persisted.history_base..].to_vec())
        })
    }

    pub(crate) fn fixed_cost(&self, key: [u8; 32], compute: impl FnOnce() -> usize) -> usize {
        if let Some((_, cost)) = self.with(|st| st.fixed_cost.filter(|(k, _)| *k == key)) {
            return cost;
        }
        let cost = compute();
        self.with(|st| st.fixed_cost = Some((key, cost)));
        cost
    }

    pub(crate) fn observation(&self) -> Option<Observation> {
        self.with(|st| st.stored.observation.clone())
    }
    pub(crate) fn observe(&self, key: [u8; 32], estimated: usize, actual: usize) {
        self.with(|st| {
            let offset = st.handoff().0;
            st.stored.observation = Some(Observation { key, offset, estimated, actual });
            if let Some(u) = &mut st.stored.usage {
                u.history = actual;
                self.publish_usage(st);
            }
        });
    }

    pub(crate) fn cost_snapshot(
        &self,
        tokenizer: &'static tiktoken_rs::CoreBPE,
        all: bool,
    ) -> (usize, String, Vec<Message>, Vec<usize>) {
        self.with(|st| {
            let (offset, summary) = st.handoff();
            st.costs.select(tokenizer, st.stored.history.len());
            let local = offset - st.persisted.history_base;
            let costs = st.costs.values[local..].to_vec();
            let messages = st.stored.history[local..]
                .iter()
                .zip(&costs)
                .filter(|(_, cost)| all || **cost == 0)
                .map(|(m, _)| m.clone())
                .collect();
            (offset, summary, messages, costs)
        })
    }

    pub(crate) fn cache_costs(
        &self,
        tokenizer: &'static tiktoken_rs::CoreBPE,
        offset: usize,
        costs: &[usize],
    ) {
        self.with(|st| {
            if !st.costs.tokenizer.is_some_and(|t| std::ptr::eq(t, tokenizer)) {
                return;
            }
            let Some(offset) = offset.checked_sub(st.persisted.history_base) else { return };
            for (i, cost) in costs.iter().enumerate() {
                // A removed attachment or changed vision capability alters projection.
                if st.stored.history[offset + i].media.is_empty() {
                    st.costs.values[offset + i] = *cost;
                }
            }
        });
    }

    pub(crate) async fn checkpoint(&self, cp: unum_proto::client::Checkpoint) -> Result<()> {
        let after = self.usage().map(|mut usage| {
            usage.summary =
                crate::context::summary_cost(crate::context::tokenizer_for(&usage.model), &cp.summary);
            usage.history = cp.after;
            usage
        });
        self.save_with(Some(cp), &[], after).await
    }

    pub(super) fn publish_usage(&self, st: &mut State) {
        st.revision += 1;
        if let Some(usage) = st.visible_usage() {
            self.emit_locked(
                st,
                CoreToClient::ContextUsage {
                    usage,
                    id: Some(self.id),
                    revision: st.revision,
                    request_id: None,
                },
            );
        }
    }
    pub(crate) fn set_usage(&self, usage: ContextUsage) {
        if self.ephemeral {
            return;
        }
        self.with(|st| {
            st.stored.usage = Some(usage);
            st.stream = StreamCost::default();
            self.publish_usage(st);
        });
    }
    pub fn context_revision(&self) -> u64 {
        self.with(|st| st.revision)
    }
    pub fn usage(&self) -> Option<ContextUsage> {
        self.with(|st| st.visible_usage())
    }
}
