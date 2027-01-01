//! One control plane per server, shared across account scopes. No JS-visible settings handle.
use std::{
    collections::VecDeque,
    sync::{Arc, Mutex},
    time::{SystemTime, UNIX_EPOCH},
};
use unum_proto::runtime::{Incident, ResourcePolicy, RuntimeFault};
tokio::task_local! {static EXECUTION:uuid::Uuid;}
pub(crate) async fn in_execution<T>(id: uuid::Uuid, work: impl Future<Output = T>) -> T {
    EXECUTION.scope(id, work).await
}
#[derive(Default)]
struct State {
    revision: i64,
    policy: ResourcePolicy,
    running: u64,
    connections: u64,
    recent: VecDeque<Incident>,
}
#[derive(Default)]
pub(crate) struct Control {
    pub(crate) write: tokio::sync::Mutex<()>,
    state: Mutex<State>,
}
pub(super) struct Permit(Arc<Control>);
impl Drop for Permit {
    fn drop(&mut self) {
        self.0.state.lock().unwrap().running -= 1;
    }
}
// A single worker may hold at most one native capsule connection. The
// admission counters are separate because commit can outlive the worker.
pub(super) struct ConnectionPermit(Arc<Control>);
impl Drop for ConnectionPermit {
    fn drop(&mut self) {
        self.0.state.lock().unwrap().connections -= 1;
    }
}
impl Control {
    pub(crate) fn apply(&self, revision: i64, policy: ResourcePolicy) {
        let mut s = self.state.lock().unwrap();
        if revision >= s.revision {
            s.revision = revision;
            s.policy = policy;
        }
    }
    pub(crate) fn policy(&self) -> ResourcePolicy {
        self.state.lock().unwrap().policy
    }
    pub(crate) fn recent(&self) -> Vec<Incident> {
        self.state.lock().unwrap().recent.iter().cloned().collect()
    }
    pub(super) fn acquire_connection(self: &Arc<Self>) -> Result<ConnectionPermit, RuntimeFault> {
        let mut state = self.state.lock().unwrap();
        let limit = state.policy.workers;
        if state.connections >= limit {
            return Err(RuntimeFault {
                code: "SQL_BUSY".into(),
                actual: Some(state.connections + 1),
                limit: Some(limit),
                unit: Some("connections".into()),
            });
        }
        state.connections += 1;
        Ok(ConnectionPermit(self.clone()))
    }
    pub(super) fn acquire(self: &Arc<Self>) -> Result<Permit, RuntimeFault> {
        let mut s = self.state.lock().unwrap();
        let max = s.policy.workers;
        if s.running >= max {
            return Err(RuntimeFault {
                code: "RUNTIME_BUSY".into(),
                actual: Some(s.running + 1),
                limit: Some(max),
                unit: Some("workers".into()),
            });
        }
        s.running += 1;
        Ok(Permit(self.clone()))
    }
    pub(super) fn report(&self, f: &RuntimeFault) {
        let mut s = self.state.lock().unwrap();
        // Nested failures may bubble through multiple exchanges. Keep one
        // record per execution so UI keys and model correlation stay stable.
        let id = EXECUTION.try_with(|id| *id).unwrap_or_else(|_| uuid::Uuid::new_v4()).to_string();
        if s.recent.iter().any(|item| item.id == id) {
            return;
        }
        let incident = Incident {
            id,
            at: SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as i64,
            code: f.code.clone(),
            actual: f.actual,
            limit: f.limit,
            unit: f.unit.clone(),
        };
        tracing::warn!(event_id=%incident.id,code=%incident.code,actual=?incident.actual,limit=?incident.limit,"runtime fault");
        s.recent.push_front(incident);
        s.recent.truncate(50);
    }
}
#[test]
fn lowering_capacity_drains_existing_workers_and_faults_are_bounded() {
    let c = Arc::new(Control::default());
    let one = c.acquire().unwrap();
    let two = c.acquire().unwrap();
    c.apply(2, ResourcePolicy { workers: 1, ..Default::default() });
    c.apply(1, ResourcePolicy::default());
    for _ in 0..55 {
        c.report(&c.acquire().err().unwrap());
    }
    assert_eq!(c.recent().len(), 50);
    assert_eq!(c.recent()[0].limit, Some(1));
    drop(two);
    assert!(c.acquire().is_err());
    drop(one);
    assert!(c.acquire().is_ok());
}

#[tokio::test]
async fn incident_matches_model_execution_without_cross_task_leaks() {
    let control = Control::default();
    let id = uuid::Uuid::new_v4();
    let fault = super::transport::timeout_fault(1000);
    in_execution(id, async {
        control.report(&fault);
        control.report(&fault)
    })
    .await;
    assert_eq!(control.recent().len(), 1);
    assert_eq!(control.recent()[0].id, id.to_string());
    control.report(&fault);
    assert_ne!(control.recent()[0].id, id.to_string());
}

#[test]
fn native_commit_retains_capacity_after_worker_exit() {
    let control = Arc::new(Control::default());
    control.apply(1, ResourcePolicy { workers: 1, ..Default::default() });
    let worker = control.acquire().unwrap();
    let native = control.acquire_connection().unwrap();
    drop(worker);
    let _next = control.acquire().unwrap();
    let fault = control.acquire_connection().err().unwrap();
    assert_eq!((fault.code.as_str(), fault.actual, fault.limit), ("SQL_BUSY", Some(2), Some(1)));
    drop(native);
    assert!(control.acquire_connection().is_ok());
}
