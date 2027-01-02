use super::*;

impl Conversation {
    pub(crate) async fn persist(&self) -> Result<()> {
        self.save_with(None, &[], None).await
    }

    // Stage the timeline marker and checkpoint in the same existing row. Publish only
    // after a successful write, while still holding the per-conversation save lock.
    pub(super) async fn save_with(
        &self,
        checkpoint: Option<unum_proto::client::Checkpoint>,
        files: &[unum_proto::client::Attachment],
        after: Option<ContextUsage>,
    ) -> Result<()> {
        let guard = self.save.lock().await;
        self.save_locked(&guard, checkpoint, files, after, None).await
    }

    pub(super) async fn save_locked(
        &self,
        guard: &tokio::sync::MutexGuard<'_, ()>,
        checkpoint: Option<unum_proto::client::Checkpoint>,
        files: &[unum_proto::client::Attachment],
        after: Option<ContextUsage>,
        promotion: Option<queue::Promotion>,
    ) -> Result<()> {
        self.save_staged(
            guard,
            checkpoint,
            files,
            after,
            promotion.map(Box::new).map(UserInput::Queued),
            None,
        )
        .await
    }

    pub(super) async fn save_staged(
        &self,
        _guard: &tokio::sync::MutexGuard<'_, ()>,
        checkpoint: Option<unum_proto::client::Checkpoint>,
        files: &[unum_proto::client::Attachment],
        after: Option<ContextUsage>,
        input: Option<UserInput>,
        delivery: Option<background::Delivery>,
    ) -> Result<()> {
        anyhow::ensure!(
            !self.ephemeral || files.is_empty(),
            "cannot send files from a temporary conversation"
        );
        if self.ephemeral {
            if let Some(checkpoint) = checkpoint {
                self.with(|st| st.stored.items.push(TranscriptItem::Compacted { checkpoint }));
            }
            return Ok(());
        }
        let mut extra = checkpoint
            .iter()
            .cloned()
            .map(|checkpoint| TranscriptItem::Compacted { checkpoint })
            .chain(files.iter().cloned().map(|file| TranscriptItem::AssistantAttachment { file }))
            .collect::<Vec<_>>();
        let (summary, mut delta, scheduled, running, usage, status, reports, mut goal) = {
            let st = self.state.lock().unwrap();
            if st.deleted {
                anyhow::ensure!(files.is_empty(), "conversation deleted");
                return Ok(());
            }
            let mut projected = None;
            let mut delta = st.persisted.snapshot(&st.stored, &extra)?;
            let inbox = &st.stored.reports;
            if let Some(d) = &delivery {
                if let background::Ack::Wait { tool, output, .. } = &d.ack {
                    delta.stage_wait(&st, *tool, output)?;
                }
                projected = st.stored.usage.clone().map(|mut u| {
                    u.history += d.cost;
                    u
                });
            }
            (
                st.stored.summary.clone(),
                delta,
                st.stored.scheduled,
                // Bit 1 keeps detached work in the indexed restart scan, even between turns.
                i64::from(st.activity.is_some()) | (i64::from(!st.background.is_empty()) << 1),
                if input.is_some() {
                    None
                } else {
                    st.projection(after.as_ref().or(projected.as_ref()), checkpoint.is_some())?
                },
                st.sidebar_status(),
                match &delivery {
                    Some(d) => d.ack.remaining(inbox)?,
                    None => serde_json::to_string(inbox)?,
                },
                st.stored.goal.clone(),
            )
        };
        let _publication = self.sidebar.publication.read().await;
        let mut tx = self.db.pool.begin().await?;
        // Resolve direct uploads and references in the transcript transaction. No
        // transient grants, compensating releases or uncommitted history on failure.
        let mut direct_message = None;
        let mut uploads = false;
        let mut promotion = None;
        match input {
            Some(UserInput::Direct(direct, start)) => {
                let Direct { text, route, ids, refs } = *direct;
                goal = start.or(goal);
                let attachments = crate::attachments::Attachments::reserve(
                    &mut tx,
                    self.db.owner,
                    self.id,
                    &ids,
                    &refs,
                    false,
                )
                .await?;
                uploads = ids.len() > refs.len();
                let message = user_message(&text, &attachments)?;
                let item = TranscriptItem::User { text, route: Some(route), attachments };
                delta.stage_user(&item, &message)?;
                extra.push(item);
                direct_message = Some(message);
            }
            Some(UserInput::Queued(mut p)) => {
                p.stage(&mut delta, &mut extra)?;
                uploads = p.write(&mut tx, self.db.owner, self.id).await?;
                promotion = Some(p);
            }
            None => {
                if let Some(d) = &delivery {
                    delta.stage_message(&d.message)?;
                }
            }
        }
        for file in files {
            crate::attachments::Attachments::publish(&mut tx, self.db.owner, self.id, file.id).await?;
        }
        let saved=sqlx::query(
            "INSERT INTO conversations (id, title, created_at, updated_at, history_count, item_count, project_id, scheduled, running, usage, activity, unread, background_reports, goal,owner_id) \
             VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15) \
             ON CONFLICT (id) DO UPDATE SET title = excluded.title, updated_at = excluded.updated_at, \
             history_count=excluded.history_count, item_count=excluded.item_count, scheduled = excluded.scheduled, running = excluded.running, \
             usage = excluded.usage, activity = excluded.activity, unread=excluded.unread, background_reports=excluded.background_reports, goal=excluded.goal WHERE conversations.owner_id=excluded.owner_id",
        )
        .bind(summary.id.to_string())
        .bind(&summary.title)
        .bind(summary.created_at as i64)
        .bind(summary.updated_at as i64)
        .bind(delta.history as i64)
        .bind(delta.items as i64)
        .bind(summary.project.map(|p| p.to_string()))
        .bind(i64::from(scheduled))
        .bind(running)
        .bind(usage)
        .bind(serde_json::to_string(&status)?)
        .bind(i64::from(status.result_seq>status.read_seq))
        .bind(reports)
        .bind(goal.as_ref().map(serde_json::to_string).transpose()?).bind(self.db.owner.to_string())
        .execute(&mut *tx)
        .await
        .context("save conversation")?;
        anyhow::ensure!(saved.rows_affected() == 1, "Conversation unavailable");
        delta.write(&mut tx, self.db.owner, self.id).await?;
        tx.commit().await?;
        if uploads || !files.is_empty() || delta.changes_gallery() {
            self.sidebar.files_changed(self.id);
        }
        let (previous, changed) = self.with(|st| {
            self.publish_goal(st, goal);
            st.persisted.committed(&delta);
            st.status = status;
            // Appends that raced the commit take precedence in the live stream.
            // Rewrite all overlapped staged slots on the next save.
            let end = delta.items - st.persisted.item_base;
            if st.stored.items.len() > end - extra.len() {
                for index in end - extra.len()..end {
                    st.persisted.mark(index);
                }
            }
            st.stored.items.extend(extra);
            if let Some(message) = direct_message {
                st.stored.history.push(message);
            } else if let Some(p) = promotion {
                p.publish(self, st);
            } else if let Some(d) = delivery {
                d.ack.publish(self, st);
                self.append(st, (d.message, d.cost));
            }
            for file in files {
                self.emit_locked(st, CoreToClient::AssistantAttachment { file: file.clone() });
            }
            if let Some(checkpoint) = checkpoint {
                self.emit_locked(st, CoreToClient::Compacted { checkpoint });
                st.stored.observation = None;
                st.stored.usage = after;
                self.publish_usage(st);
            }
            let visible = (!scheduled).then_some(summary);
            let changed = st.committed_summary != visible;
            let previous = st.committed.replace(status).filter(|_| st.committed_summary.is_some());
            st.committed_summary = visible;
            (previous, changed)
        });
        if scheduled && changed {
            self.sidebar.remove(self.id);
        } else if !scheduled {
            if changed {
                self.sidebar.conversations_changed();
            }
            self.sidebar.publish(previous, status);
        }
        Ok(())
    }

    pub(crate) async fn persist_logged(&self) {
        if let Err(e) = self.persist().await {
            warn!(id = %self.id, "saving conversation failed: {e:#}");
        }
    }
}
