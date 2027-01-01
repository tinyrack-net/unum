//! A closing tab saves its sign-ins. A refresh that starts right after the owner
//! signed in must see them, so closes are registered before anyone hears of them.
use super::*;
use crate::runtime::refresh::Blocked;
use std::time::Instant;
use tokio::sync::watch;

const SAVE_WAIT: Duration = Duration::from_secs(30);
/// How long an unreported failed save still concerns the next refresh.
const FAILURE_KEPT: Duration = Duration::from_secs(600);

/// Widens the race between a closed viewer and a refresh.
#[cfg(test)]
pub(crate) const SLOW_SAVE: Duration = Duration::from_millis(1500);

type Key = (Uuid, Option<Uuid>);

#[derive(Default)]
struct Entry {
    pending: usize,
    failed: Option<Instant>,
}

/// Per account and profile. Waiting here holds no lock, so it delays nobody else.
#[derive(Clone)]
pub(super) struct Closings(Arc<watch::Sender<HashMap<Key, Entry>>>);
impl Default for Closings {
    fn default() -> Self {
        Self(Arc::new(watch::Sender::new(HashMap::new())))
    }
}
impl Closings {
    pub(super) fn begin(&self, owner: Uuid, profile: Option<Uuid>) -> Closing {
        let key = (owner, profile);
        self.0.send_modify(|all| all.entry(key).or_default().pending += 1);
        Closing { all: self.clone(), key, saved: false, optional: false }
    }

    async fn settled(&self, owner: Uuid, profile: Option<Uuid>, limit: Duration) -> Result<()> {
        let key = (owner, profile);
        let mut changes = self.0.subscribe();
        let idle = changes.wait_for(|all| all.get(&key).is_none_or(|e| e.pending == 0));
        if tokio::time::timeout(limit, idle).await.is_err() {
            bail!(Blocked("The last sign-in is still being saved. Try again."));
        }
        // Report a lost sign-in once. The owner decides whether to sign in again.
        let mut failed = false;
        self.0.send_if_modified(|all| {
            if let Some(e) = all.get(&key).filter(|e| e.pending == 0) {
                failed = e.failed.is_some_and(|at| at.elapsed() < FAILURE_KEPT);
                all.remove(&key);
            }
            false
        });
        anyhow::ensure!(!failed, Blocked("The last sign-in could not be saved. Sign in again."));
        Ok(())
    }
}

/// Dropping it without a finished save counts as a failure.
pub(super) struct Closing {
    all: Closings,
    key: Key,
    saved: bool,
    /// Nobody signed in here, so a lost save is not worth reporting.
    optional: bool,
}
impl Closing {
    pub(super) async fn finish(self, session: &Session) {
        let saved = session.close_saved().await.is_ok();
        self.done(saved);
    }
    // Consumes the whole guard: assigning its field from an async block would only
    // capture a copy and release the registration early.
    pub(super) fn done(mut self, saved: bool) {
        self.saved = saved;
    }
}
impl Drop for Closing {
    fn drop(&mut self) {
        self.all.0.send_modify(|all| {
            let Some(e) = all.get_mut(&self.key) else { return };
            e.pending -= 1;
            if !self.saved && !self.optional {
                e.failed = Some(Instant::now());
            }
            if e.pending == 0 && e.failed.is_none() {
                all.remove(&self.key);
            }
        });
    }
}

/// A tab the owner drives without a chat. It saves and closes when dropped.
pub(crate) struct DirectTab {
    session: Arc<Session>,
    closings: Closings,
    owner: Uuid,
    profile: Uuid,
}
impl std::ops::Deref for DirectTab {
    type Target = Session;
    fn deref(&self) -> &Session {
        &self.session
    }
}
impl Drop for DirectTab {
    fn drop(&mut self) {
        // Registered here, before the socket can report that it closed.
        let closing = self.closings.begin(self.owner, Some(self.profile));
        let session = self.session.clone();
        tokio::spawn(async move {
            #[cfg(test)]
            tokio::time::sleep(SLOW_SAVE).await;
            closing.finish(&session).await
        });
    }
}

impl Browsers {
    pub(crate) fn in_background(&self) -> Self {
        Self { background: true, ..self.clone() }
    }
    pub(super) fn closing(&self, profile: Option<Uuid>) -> Closing {
        let mut closing = self.closings.begin(self.owner, profile);
        closing.optional = self.background;
        closing
    }

    pub(crate) async fn direct_tab(&self, profile: Uuid) -> Result<DirectTab> {
        let session = self.direct(profile).await?;
        Ok(DirectTab { session, closings: self.closings.clone(), owner: self.owner, profile })
    }

    /// Wait until closing tabs of this profile saved their sign-ins. Tabs still in
    /// use are not waited for: their changes are unsaved and stay unseen.
    pub(super) async fn sign_ins_saved(&self) -> Result<()> {
        self.closings.settled(self.owner, self.profile, SAVE_WAIT).await
    }

    #[cfg(test)]
    pub(crate) fn saving(&self, profile: Uuid) -> bool {
        self.closings.0.borrow().get(&(self.owner, Some(profile))).is_some_and(|e| e.pending > 0)
    }
    /// Test synchronization: this isolated browser has no other refreshes.
    #[cfg(test)]
    pub(crate) async fn wait_for_save_observer(&self) {
        tokio::time::timeout(Duration::from_secs(10), async {
            while self.closings.0.receiver_count() == 0 {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("refresh never reached the sign-in save barrier");
    }

    /// A close that ends when the returned function is called with its result.
    #[cfg(test)]
    pub(crate) fn hold_close(&self, profile: Uuid) -> impl FnOnce(bool) + use<> {
        let closing = self.closings.begin(self.owner, Some(profile));
        move |saved| closing.done(saved)
    }
    #[cfg(test)]
    pub(crate) fn open_tabs(&self) -> usize {
        self.sessions.lock().unwrap().active.keys().filter(|slot| slot.0 == self.owner).count()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn waits_only_for_the_same_profile_and_reports_a_failure_once() -> Result<()> {
        let all = Closings::default();
        let (owner, limit) = (Uuid::new_v4(), Duration::from_millis(20));
        let [first, work] = [1, 2].map(|n| Some(Uuid::from_u128(n)));
        let slow = all.begin(owner, first);
        all.settled(owner, work, limit).await?;
        all.settled(Uuid::new_v4(), first, limit).await?;
        let error = all.settled(owner, first, limit).await.unwrap_err();
        assert!(error.is::<Blocked>() && error.to_string().contains("still being saved"));
        let waiting = all.settled(owner, first, Duration::from_secs(30));
        tokio::pin!(waiting);
        assert!(futures::poll!(&mut waiting).is_pending());
        drop(slow);
        assert!(waiting.await.unwrap_err().to_string().contains("could not be saved"));
        all.settled(owner, first, limit).await?;
        all.begin(owner, first).done(true);
        all.settled(owner, first, limit).await?;
        assert!(all.0.borrow().is_empty());
        Ok(())
    }
}
