use super::*;

impl Conversations {
    /// Slice each log independently: a single model message can produce many UI blocks.
    pub(super) async fn slice(
        &self,
        source: &Conversation,
        request: &unum_proto::client::BranchRequest,
        files: &crate::attachments::Attachments,
    ) -> Result<Stored> {
        anyhow::ensure!(source.db.owner == self.db.owner, "Conversation unavailable");
        let (item_base, history_base) = source.with(|st| (st.persisted.item_base, st.persisted.history_base));
        let mut prefix_items = source.prefix::<TranscriptItem>("items", item_base).await?;
        let mut prefix_history = source.prefix::<Message>("history", history_base).await?;
        let mut stored = source.with(|st| -> Result<Stored> {
            if st.deleted
                || st.stored.scheduled
                || (request.regenerate && (st.activity.is_some() || !st.background.is_empty()))
            {
                bail!("Conversation unavailable or busy");
            }
            prefix_items.extend_from_slice(&st.stored.items);
            prefix_history.extend_from_slice(&st.stored.history);
            let mut original = Stored {
                goal: None,
                reports: vec![],
                items: prefix_items,
                history: prefix_history,
                summary: st.stored.summary.clone(),
                scheduled: false,
                usage: None,
                observation: None,
            };
            let mut users =
                original.items.iter().enumerate().filter(|(_, i)| matches!(i, TranscriptItem::User { .. }));
            let (start, _) = users.nth(request.turn).context("Unknown turn")?;
            let end = users.next().map_or(original.items.len(), |(i, _)| i);
            let mut prompts = original.history.iter().enumerate().filter(|(_, m)| owner_prompt(m));
            let (prompt, _) = prompts.nth(request.turn).context("Missing user message")?;
            let limit = prompts.next().map_or(original.history.len(), |(i, _)| i);
            // While a reply is running, only a later user message in both logs
            // proves that the requested turn has ended. Never copy the live tail.
            if st.activity.is_some() && (end == original.items.len() || limit == original.history.len()) {
                bail!(InvalidBranch("Cannot branch from a reply in progress"));
            }
            original.items.truncate(if request.regenerate { start + 1 } else { end });
            original.history.truncate(if request.regenerate { prompt + 1 } else { limit });
            Ok(original)
        })?;
        files.mark_removed(source.id, &mut stored.items).await?;
        if request.edited_text.is_some() || request.keep_attachments.is_some() {
            if !request.regenerate {
                bail!(InvalidBranch("Editing requires regeneration"));
            }
            let Some(TranscriptItem::User { text, attachments, .. }) = stored.items.last_mut() else {
                bail!("Missing user turn");
            };
            if let Some(edited) = &request.edited_text {
                text.clone_from(edited);
            }
            if let Some(ids) = &request.keep_attachments {
                attachments.retain(|a| a.metadata.removal.is_none() && ids.contains(&a.id));
                if attachments.len() != ids.len() {
                    bail!(InvalidBranch("Duplicate or unavailable attachment for this turn"));
                }
            }
            if text.trim().is_empty() && !attachments.iter().any(|a| a.metadata.removal.is_none()) {
                bail!(InvalidBranch("Enter a message or retain an attachment"));
            }
        }
        Ok(stored)
    }

    pub async fn branch(
        &self,
        source: &Conversation,
        request: &unum_proto::client::BranchRequest,
        files: &crate::attachments::Attachments,
    ) -> Result<Arc<Conversation>> {
        anyhow::ensure!(!request.regenerate, "Regeneration must stay in the source conversation");
        let mut stored = {
            let _guard = source.save.lock().await;
            self.slice(source, request, files).await?
        };
        // Only the source owns outstanding work. Seal the copied history without
        // signalling cancellation or replaying calls in either conversation.
        for item in &mut stored.items {
            match item {
                TranscriptItem::Request { state, .. } if matches!(state, RequestState::Pending) => {
                    *state = RequestState::Cancelled;
                }
                TranscriptItem::Tool { ok, output, .. } if ok.is_none() => {
                    *ok = Some(false);
                    *output = Some(FORK_PENDING.into());
                }
                TranscriptItem::Subagent { run } if run.status.active() => {
                    run.status = unum_proto::subagents::Status::Interrupted;
                    run.finished_at = Some(now());
                }
                _ => {}
            }
        }
        stored.close_missing_calls(FORK_PENDING);
        let id = Uuid::new_v4();
        stored.summary.id = id;
        stored.summary.is_main = false;
        stored.summary.created_at = now();
        stored.summary.updated_at = stored.summary.created_at;
        stored.summary.title = format!("⑂ {}", stored.summary.title);
        // File IDs in the transcript, tool results and model history remain identical.
        self.insert(stored, Some(source.id)).await
    }

    /// Hold the same admission lock through model resolution and the atomic rewrite.
    pub async fn regeneration<'a>(
        &self,
        source: &'a Conversation,
        request: &unum_proto::client::BranchRequest,
        files: &crate::attachments::Attachments,
    ) -> Result<Regeneration<'a>> {
        anyhow::ensure!(request.regenerate, "Regeneration required");
        let guard = source.save.lock().await;
        let stored = self.slice(source, request, files).await?;
        Ok(Regeneration { source, guard, stored })
    }
}
