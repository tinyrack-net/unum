use super::*;
use std::{collections::HashSet, sync::Weak};

// Only tasks and open clients own transcripts. Serialize admission per stripe,
// including cold loads, so two opens can't install independent turn locks.
#[derive(Default)]
pub(super) struct RuntimeManager {
    gates: [tokio::sync::Mutex<()>; 32],
    live: Mutex<HashMap<Uuid, Weak<Conversation>>>,
    // Chat approvals live for this server session, not just one open socket.
    grants: Mutex<HashMap<Uuid, HashSet<(u64, String)>>>,
}

impl RuntimeManager {
    pub(super) async fn lock(&self, id: Uuid) -> tokio::sync::MutexGuard<'_, ()> {
        self.gates[id.as_bytes()[0] as usize % self.gates.len()].lock().await
    }

    pub(super) fn lookup(&self, id: Uuid) -> Option<Arc<Conversation>> {
        self.live.lock().unwrap().get(&id).and_then(Weak::upgrade)
    }

    pub(super) fn install(self: &Arc<Self>, mut c: Conversation) -> Arc<Conversation> {
        c.runtime = Some(self.clone());
        let c = Arc::new(c);
        self.live.lock().unwrap().insert(c.id, Arc::downgrade(&c));
        c
    }

    pub(super) fn retire(&self, id: Uuid) {
        self.live.lock().unwrap().remove(&id);
        self.grants.lock().unwrap().remove(&id);
    }
}

impl Drop for Conversation {
    fn drop(&mut self) {
        if let Some(manager) = &self.runtime {
            let mut live = manager.live.lock().unwrap();
            // A restored or concurrently reopened handle may already own the slot.
            if live.get(&self.id).is_some_and(|w| std::ptr::eq(w.as_ptr(), self)) {
                live.remove(&self.id);
            }
        }
    }
}

impl Conversation {
    // Only chain successful edits in this turn. An intervening owner edit or policy change breaks the chain.
    pub(crate) fn capsule_edit_allowed(&self, id: &str, policy: u64, revision: i64, epoch: &str) -> bool {
        self.with(|st| {
            st.capsule_edits.get(id).is_some_and(|(p, r, e)| *p == policy && *r == revision && e == epoch)
        })
    }
    pub(crate) fn record_capsule_edit(&self, id: &str, policy: u64, revision: i64, epoch: String) {
        self.with(|st| {
            st.capsule_edits.insert(id.into(), (policy, revision, epoch));
        });
    }

    pub(crate) fn granted(&self, revision: u64, key: &str) -> bool {
        self.with(|st| {
            !st.deleted
                && self.runtime.as_ref().is_some_and(|r| {
                    r.grants
                        .lock()
                        .unwrap()
                        .get(&self.id)
                        .is_some_and(|g| g.contains(&(revision, key.to_owned())))
                })
        })
    }
    pub(crate) fn grant(&self, revision: u64, key: String) {
        self.with(|st| {
            if !st.deleted
                && let Some(r) = &self.runtime
            {
                r.grants.lock().unwrap().entry(self.id).or_default().insert((revision, key));
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn independent_chats_do_not_wait_for_other_turns_to_finish() -> Result<()> {
        let chats = Conversations::load(Db::connect("sqlite::memory:").await?).await?;
        let route = TurnModel {
            agent_id: None,
            provider: Uuid::nil(),
            model: "mock".into(),
            context_window: None,
            effort: None,
        };
        let mut active = Vec::new();
        // Keep earlier turns live, including scheduled work, without calling a provider.
        for i in 0..32 {
            let scheduled = i % 2 == 0;
            let c = chats.create_run("test", None, scheduled).await?;
            prepare_turn(&c, "test".into(), None, route.clone(), scheduled, vec![]).await?;
            active.push(c);
        }
        assert!(active.iter().all(|c| c.with(|s| s.activity.is_some())));
        // A second writer to the same transcript is still a conflict.
        assert!(prepare_turn(&active[1], "duplicate".into(), None, route, false, vec![]).await.is_err());
        for c in active {
            c.finish(None).await?;
        }
        Ok(())
    }

    #[tokio::test]
    async fn cold_opens_share_one_runtime_and_release_it() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let chats = Conversations::load(db.clone()).await?;
        let id = chats.create("chat", None).await?.id;
        assert!(chats.runtimes.live.lock().unwrap().is_empty());
        let (a, b) = tokio::try_join!(chats.get(id), chats.get(id))?;
        let (a, b) = (a.unwrap(), b.unwrap());
        assert!(Arc::ptr_eq(&a, &b));
        a.grant(7, "read".into());
        let weak = Arc::downgrade(&a);
        drop((a, b));
        assert!(weak.upgrade().is_none());
        assert!(chats.runtimes.live.lock().unwrap().is_empty());
        let old = chats.get(id).await?.unwrap();
        assert!(old.granted(7, "read") && !old.granted(8, "read"));
        assert!(chats.archive(id).await? && chats.restore(id).await?);
        let new = chats.get(id).await?.unwrap();
        old.grant(7, "read".into());
        drop(old);
        assert!(!new.granted(7, "read"));
        assert!(Arc::ptr_eq(&new, &chats.current(id).unwrap()));
        Ok(())
    }

    #[tokio::test]
    async fn startup_and_metadata_queries_do_not_decode_idle_bodies() -> Result<()> {
        let db = Db::connect("sqlite::memory:").await?;
        let project = Uuid::new_v4();
        let chats = Conversations::load(db.clone()).await?;
        let id = chats.create("cold", Some(project)).await?.id;
        let scheduled = chats.create_run("task", Some(project), true).await?.id;
        sqlx::query("UPDATE conversations SET history_count=1,item_count=1").execute(&db.pool).await?;
        sqlx::query("INSERT INTO conversation_entries(conversation_id,stream,position,payload) SELECT id,s.stream,0,'not-json' FROM conversations, (SELECT 'history' AS stream UNION ALL SELECT 'items') s")
            .execute(&db.pool).await?;
        let chats = Conversations::load(db).await?;
        assert_eq!(chats.list().await?.len(), 1);
        assert_eq!(chats.project_ids(project).await?, vec![id]);
        let (event, _) = chats.sidebar.subscribe(false).await?;
        assert!(
            matches!(event,unum_proto::client::ActivityEvent::Snapshot{activities,..} if activities.len()==1 && activities[0].id==id)
        );
        assert!(chats.runtimes.live.lock().unwrap().is_empty());
        assert!(chats.get(id).await.is_err());
        assert!(!chats.delete_scheduled(id).await?);
        assert!(chats.delete_scheduled(scheduled).await?);
        assert!(chats.delete(id).await?);
        assert!(chats.get(id).await?.is_none());
        Ok(())
    }
}
