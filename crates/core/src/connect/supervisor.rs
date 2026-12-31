//! Maintain one outbound rendezvous per approved remote device. No task runs
//! on direct-only installations. A failed inventory read never grants access.
use super::{ServerIdentity, activation::BoundRelay, transport};
use crate::App;
use std::{
    collections::{HashMap, HashSet},
    sync::Arc,
    time::Duration,
};
use tokio::{
    task::{JoinHandle, JoinSet},
    time::{Instant, MissedTickBehavior, interval, sleep, timeout},
};

const INVENTORY: Duration = Duration::from_secs(5);
const STANDBY: Duration = Duration::from_secs(6 * 60 * 60);

pub(crate) struct Supervisor(JoinHandle<()>, tokio::sync::oneshot::Sender<()>);
impl Supervisor {
    pub(super) async fn shutdown(self) {
        let _ = self.1.send(());
        let _ = self.0.await;
    }
}

pub(crate) fn start(root: &Arc<App>, identity: Arc<ServerIdentity>) -> Option<Supervisor> {
    let (stop, stopped) = tokio::sync::oneshot::channel();
    identity.active_relay()?;
    Some(Supervisor(tokio::spawn(run(root.clone(), identity, stopped)), stop))
}

async fn run(root: Arc<App>, identity: Arc<ServerIdentity>, mut stopped: tokio::sync::oneshot::Receiver<()>) {
    let mut tick = interval(INVENTORY);
    tick.set_missed_tick_behavior(MissedTickBehavior::Delay);
    let mut tasks = JoinSet::new();
    let mut workers = HashMap::<_, tokio::task::AbortHandle>::new();
    loop {
        tokio::select! {
            biased;
            _=&mut stopped=>break,
            _=tick.tick()=>{},
            _=tasks.join_next(),if !tasks.is_empty()=>continue,
        }
        let rows = tokio::select! {
            biased;
            _=&mut stopped => break,
            rows=timeout(INVENTORY, root.store.active_connect_remotes(identity.server_id))=>rows,
        };
        let wanted = rows.ok().and_then(Result::ok).unwrap_or_default().into_iter().collect::<HashSet<_>>();
        workers.retain(|key, task| {
            if !wanted.contains(key) {
                task.abort();
                return false;
            }
            !task.is_finished()
        });
        for key @ (owner, session, device) in wanted {
            workers.entry(key).or_insert_with(|| {
                tasks.spawn(maintain(root.clone(), identity.clone(), BoundRelay { owner, session, device }))
            });
        }
    }
    tasks.shutdown().await;
}

async fn maintain(root: Arc<App>, identity: Arc<ServerIdentity>, target: BoundRelay) {
    let owner = root.for_owner(target.owner);
    let mut delay = 1u64;
    loop {
        if !owner.is_active() {
            return;
        }
        if let Some(socket) =
            identity.relay_session_once(&owner.store, target.session, target.device, STANDBY).await
        {
            let started = Instant::now();
            transport::outbound_session(socket, &identity, root.clone(), target).await;
            if started.elapsed() >= Duration::from_secs(15) {
                delay = 1;
            }
        }
        // A transient connection error is not evidence of revocation. The
        // inventory loop cancels obsolete bindings even during this sleep.
        let jitter = rand::random::<u16>() as u64 % 500;
        sleep(Duration::from_millis(1000 * delay + jitter)).await;
        delay = (delay * 2).min(60);
    }
}
