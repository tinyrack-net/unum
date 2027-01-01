use super::*;
use std::{collections::HashSet, sync::Weak};

type ConversationGrants = HashMap<(Uuid, Uuid), HashSet<(u64, String)>>;

// Only tasks and open clients own transcripts. Serialize admission per stripe,
// including cold loads, so two opens can't install independent turn locks.
#[derive(Default)]
pub(super) struct RuntimeManager {
    suspended: Mutex<HashSet<Uuid>>,
    sidebars: Mutex<HashMap<Uuid, Weak<Sidebar>>>,
    gates: [tokio::sync::Mutex<()>; 32],
    live: Mutex<HashMap<(Uuid, Uuid), Weak<Conversation>>>,
    // Chat approvals live for this server session, not just one open socket.
    grants: Mutex<ConversationGrants>,
}

impl Conversations {
    pub(crate) fn suspend(&self) {
        self.runtimes.suspended.lock().unwrap().insert(self.db.owner);
        // Don't drop the final Arc under live's lock (Conversation::drop takes it).
        let live: Vec<_> = self
            .runtimes
            .live
            .lock()
            .unwrap()
            .iter()
            .filter(|((owner, _), _)| *owner == self.db.owner)
            .filter_map(|(_, w)| w.upgrade())
            .collect();
        for conv in live {
            conv.stop();
        }
    }

    pub(crate) fn resume(&self) {
        self.runtimes.suspended.lock().unwrap().remove(&self.db.owner);
    }
}

impl RuntimeManager {
    pub(super) fn sidebar(&self, db: &Db) -> Arc<Sidebar> {
        let mut active = self.sidebars.lock().unwrap();
        if let Some(sidebar) = active.get(&db.owner).and_then(Weak::upgrade) {
            return sidebar;
        }
        active.retain(|_, w| w.strong_count() != 0);
        let sidebar = Arc::new(Sidebar::new(db.clone()));
        db.observe(&sidebar);
        active.insert(db.owner, Arc::downgrade(&sidebar));
        sidebar
    }
    pub(super) fn suspended(&self, owner: Uuid) -> bool {
        self.suspended.lock().unwrap().contains(&owner)
    }

    pub(super) async fn lock(&self, id: Uuid) -> tokio::sync::MutexGuard<'_, ()> {
        self.gates[id.as_bytes()[0] as usize % self.gates.len()].lock().await
    }

    pub(super) fn lookup(&self, owner: Uuid, id: Uuid) -> Option<Arc<Conversation>> {
        self.live.lock().unwrap().get(&(owner, id)).and_then(Weak::upgrade)
    }

    pub(super) fn install(self: &Arc<Self>, mut c: Conversation) -> Arc<Conversation> {
        c.runtime = Some(self.clone());
        let c = Arc::new(c);
        self.live.lock().unwrap().insert((c.db.owner, c.id), Arc::downgrade(&c));
        c
    }

    pub(super) fn retire(&self, owner: Uuid, id: Uuid) {
        self.live.lock().unwrap().remove(&(owner, id));
        self.grants.lock().unwrap().remove(&(owner, id));
    }
}

impl Drop for Conversation {
    fn drop(&mut self) {
        if let Some(manager) = &self.runtime {
            let mut live = manager.live.lock().unwrap();
            // A restored or concurrently reopened handle may already own the slot.
            if live.get(&(self.db.owner, self.id)).is_some_and(|w| std::ptr::eq(w.as_ptr(), self)) {
                live.remove(&(self.db.owner, self.id));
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
                        .get(&(self.db.owner, self.id))
                        .is_some_and(|g| g.contains(&(revision, key.to_owned())))
                })
        })
    }
    pub(crate) fn grant(&self, revision: u64, key: String) {
        self.with(|st| {
            if !st.deleted
                && let Some(r) = &self.runtime
            {
                r.grants.lock().unwrap().entry((self.db.owner, self.id)).or_default().insert((revision, key));
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    async fn owners() -> Result<(Conversations, Conversations)> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let id = Uuid::new_v4();
        sqlx::query("INSERT INTO accounts(id,email,display_name,role,status) VALUES($1,'second@example.invalid','Second','user','active')")
            .bind(id.to_string()).execute(&db.pool).await?;
        let first = Conversations::load(db).await?;
        let second = first.scoped(id);
        Ok((first, second))
    }

    #[tokio::test]
    async fn owner_scopes_isolate_live_cold_and_archived_chats() -> Result<()> {
        let (a, b) = owners().await?;
        let owner = b.db.owner;
        let again = a.scoped(owner);
        assert!(Arc::ptr_eq(&a.runtimes, &b.runtimes));
        assert!(Arc::ptr_eq(&again.sidebar, &b.sidebar));
        let weak = Arc::downgrade(&b.sidebar);
        let (_, mut primary) = a.sidebar.subscribe(false).await?;
        let (_, mut secondary) = again.sidebar.subscribe(false).await?;
        b.db.changed("settings");
        assert!(secondary.try_recv().is_ok());
        let c = b.create("second", None).await?;
        let id = c.id;
        c.grant(1, "read".into());
        assert!(Arc::ptr_eq(&c, &again.get(id).await?.unwrap()));
        assert!(a.current(id).is_none() && a.get(id).await?.is_none());
        assert!(
            matches!(a.list().await?.as_slice(), [main] if main.is_main) && a.summary(id).await?.is_none()
        );
        assert!(a.transcript(id, 0, 10).await?.is_none());
        assert!(!a.archive(id).await? && !a.delete(id).await?);
        let (snapshot, _) = a.sidebar.subscribe(false).await?;
        assert!(
            matches!(snapshot,unum_proto::client::ActivityEvent::Snapshot{activities,..} if activities.len()==1 && activities[0].id!=id)
        );
        drop((again, b));
        assert!(weak.upgrade().is_some());
        drop(c);
        assert!(weak.upgrade().is_none());
        assert!(a.get(id).await?.is_none());
        let b = a.scoped(owner);
        assert!(b.get(id).await?.unwrap().granted(1, "read"));
        assert!(b.archive(id).await?);
        assert!(a.archived().await?.conversations.is_empty());
        assert!(a.archived_items(id).await?.is_none());
        assert!(!a.restore(id).await? && !a.delete(id).await?);
        assert_eq!(b.archive_days().await?, 0);
        b.set_archive_days(30, 0).await?;
        assert_eq!(b.archive_days().await?, 30);
        assert_eq!(a.archive_days().await?, 0);
        assert!(b.restore(id).await?);
        assert!(primary.is_empty());
        assert!(primary.try_recv().is_err());
        Ok(())
    }

    #[tokio::test]
    async fn owner_recovery_is_global_but_suspend_is_local() -> Result<()> {
        let (a, b) = owners().await?;
        let route = TurnModel {
            agent_id: None,
            provider: Uuid::nil(),
            model: "mock".into(),
            context_window: None,
            effort: None,
        };
        let one = a.create("one", None).await?;
        let two = b.create("two", None).await?;
        let owner = b.db.owner;
        let id = two.id;
        prepare_turn(&one, "one".into(), None, route.clone(), false, vec![]).await?;
        b.suspend();
        assert!(!*one.stop_signal().borrow());
        a.resume();
        assert!(prepare_turn(&two, "two".into(), None, route.clone(), false, vec![]).await.is_err());
        a.scoped(owner).resume();
        prepare_turn(&two, "two".into(), None, route, false, vec![]).await?;
        two.queue_add(Uuid::new_v4(), "later".into(), vec![], vec![], SendMode::FollowUp, Uuid::nil())
            .await?;
        a.suspend();
        assert!(*one.stop_signal().borrow() && !*two.stop_signal().borrow());
        let db = a.db.clone();
        drop((one, two, a, b));
        let root = Conversations::load(db).await?;
        assert!(root.repository.interrupted().await?.is_empty());
        assert!(root.get(id).await?.is_none());
        let recovered = root.scoped(owner).get(id).await?.unwrap();
        assert!(recovered.with(|st| st.queue.paused
            && st.queue.pending.len() == 1
            && st.status.outcome == Some(TurnOutcome::Interrupted)));
        Ok(())
    }

    #[tokio::test]
    async fn foreign_children_cannot_reference_another_owner() -> Result<()> {
        let (a, b) = owners().await?;
        let id = a.create("one", None).await?.id;
        for sql in [
            "INSERT INTO conversation_entries(owner_id,conversation_id,stream,position,payload) VALUES($1,$2,'items',0,'{}')",
            "INSERT INTO conversation_queues(owner_id,conversation_id,revision,paused,pending) VALUES($1,$2,0,0,'[]')",
            "INSERT INTO queue_receipts(owner_id,conversation_id,id,digest) VALUES($1,$2,'m','test')",
        ] {
            let error = sqlx::query(sql)
                .bind(b.db.owner.to_string())
                .bind(id.to_string())
                .execute(&b.db.pool)
                .await
                .unwrap_err();
            assert!(error.as_database_error().is_some_and(|e| e.is_foreign_key_violation()), "{error}");
        }
        Ok(())
    }

    #[tokio::test]
    async fn independent_chats_do_not_wait_for_other_turns_to_finish() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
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
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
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
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let project = Uuid::new_v4();
        seed_project(&db, project).await?;
        let chats = Conversations::load(db.clone()).await?;
        let id = chats.create("cold", Some(project)).await?.id;
        let scheduled = chats.create_run("task", Some(project), true).await?.id;
        sqlx::query("UPDATE conversations SET history_count=1,item_count=1").execute(&db.pool).await?;
        sqlx::query("INSERT INTO conversation_entries(conversation_id,stream,position,payload,owner_id) SELECT id,s.stream,0,'not-json',owner_id FROM conversations, (SELECT 'history' AS stream UNION ALL SELECT 'items') s")
            .execute(&db.pool).await?;
        let chats = Conversations::load(db).await?;
        assert_eq!(chats.list().await?.len(), 2);
        assert_eq!(chats.project_ids(project).await?, vec![id]);
        let (event, _) = chats.sidebar.subscribe(false).await?;
        assert!(
            matches!(event,unum_proto::client::ActivityEvent::Snapshot{activities,..} if activities.len()==2 && activities.iter().any(|a| a.id==id))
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
