//! Online devices and their capabilities (see `unum_proto::device`).
//!
//! Each app connection registers here with the tools the user turned on. The
//! agent gets `device_<tool>` tools built from whatever is online at the start
//! of a turn; a call goes to the named device and waits for its answer.

use std::{
    collections::{BTreeMap, HashMap, HashSet},
    sync::{Arc, Mutex},
    time::Duration,
};

use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use tokio::sync::{mpsc, oneshot};
use unum_proto::device::{CoreToDevice, DeviceTool, OnlineDevice};
use uuid::Uuid;

use crate::{
    llm::{FunctionSpec, ToolSpec},
    policy::{self, Decision, Policy},
};

mod capture;
pub(crate) use capture::{CaptureTarget, MAX_CAPTURE_BYTES};

/// How long a device may take to answer (a location fix can be slow).
const CALL_TIMEOUT: Duration = Duration::from_secs(60);

struct Conn {
    session: Uuid,
    name: String,
    platform: String,
    app_version: String,
    update_state: Option<String>,
    update_host: Option<String>,
    tools: Vec<DeviceTool>,
    tx: mpsc::Sender<CoreToDevice>,
    capture: capture::Offer,
    pending: HashMap<Uuid, oneshot::Sender<(bool, String)>>,
}

#[derive(Default)]
struct Registry {
    suspended: HashSet<Uuid>,
    conns: BTreeMap<(Uuid, Uuid), Conn>,
}

#[derive(Clone)]
pub struct Devices {
    owner: Uuid,
    registry: Arc<Mutex<Registry>>,
}
impl Default for Devices {
    fn default() -> Self {
        Self { owner: crate::PRIMARY, registry: Default::default() }
    }
}

impl Registry {
    fn owned(&self, owner: Uuid) -> impl Iterator<Item = (&Uuid, &Conn)> + Clone {
        self.conns.range((owner, Uuid::nil())..=(owner, Uuid::max())).map(|((_, id), c)| (id, c))
    }
    fn sorted(&self, owner: Uuid) -> Vec<(&Uuid, &Conn)> {
        let mut rows: Vec<_> = self.owned(owner).collect();
        rows.sort_unstable_by_key(|(_, c)| &c.name);
        rows
    }
    fn disconnect(&mut self, owner: Uuid, id: Uuid) {
        if let Some(mut c) = self.conns.remove(&(owner, id)) {
            c.cancel_capture();
            for (_, tx) in c.pending {
                let _ = tx.send((false, "the device went offline".into()));
            }
        }
    }
}

// `device_list` is server-owned, never a remotely supplied capability.
fn capabilities(mut tools: Vec<DeviceTool>) -> Vec<DeviceTool> {
    tools.retain(|t| {
        !matches!(t.name.as_str(), "list" | "capture" | "capsule_capture")
            && !t.name.starts_with("capture_")
            && unum_proto::device::valid_tool_name(&t.name)
    });
    tools.sort_by(|a, b| a.name.cmp(&b.name));
    tools.dedup_by(|a, b| a.name == b.name);
    tools
}

fn allowed(policy: &Policy, name: &str) -> bool {
    policy::rule(policy, name) != Some(Decision::Deny)
}

impl Devices {
    pub(crate) fn scoped(&self, owner: Uuid) -> Self {
        Self { owner, registry: self.registry.clone() }
    }
    fn registry(&self) -> std::sync::MutexGuard<'_, Registry> {
        self.registry.lock().unwrap()
    }

    pub fn connect(
        &self,
        (session, session_name): (Uuid, &str),
        platform: String,
        app_version: String,
        update_state: Option<String>,
        tools: Vec<DeviceTool>,
        tx: mpsc::Sender<CoreToDevice>,
    ) -> Uuid {
        let id = Uuid::new_v4();
        let mut registry = self.registry();
        if registry.suspended.contains(&self.owner) {
            // Drop tx to close a socket racing suspension.
            return id;
        }
        // Names must be unique for the agent: a second "Pixel" becomes "Pixel 2".
        let base = session_name.trim();
        let base = if base.is_empty() { "device" } else { base };
        let mut name = base.to_string();
        let mut n = 2;
        while registry.owned(self.owner).any(|(_, c)| c.name.eq_ignore_ascii_case(&name)) {
            name = format!("{base} {n}");
            n += 1;
        }
        let tools = capabilities(tools);
        registry.conns.insert(
            (self.owner, id),
            Conn {
                session,
                name,
                platform,
                app_version,
                update_state,
                update_host: None,
                tools,
                tx,
                capture: Default::default(),
                pending: HashMap::new(),
            },
        );
        id
    }

    pub fn set_update_host(&self, id: Uuid, environment: Option<String>) {
        if let Some(c) = self.registry().conns.get_mut(&(self.owner, id)) {
            c.update_host = environment;
        }
    }

    pub fn set_update_state(&self, id: Uuid, state: String) {
        if let Some(c) = self.registry().conns.get_mut(&(self.owner, id)) {
            c.update_state = Some(state);
        }
    }

    /// Queue only; never wait for an updater or expose it as an agent tool.
    pub fn request_update(&self, id: Uuid) -> Result<()> {
        let registry = self.registry();
        let c = registry.conns.get(&(self.owner, id)).context("device is not online")?;
        if c.update_state.is_none() {
            bail!("device does not offer updates");
        }
        c.tx.try_send(CoreToDevice::RequestUpdate).context("could not queue device update")
    }

    pub fn set_tools(&self, id: Uuid, tools: Vec<DeviceTool>) {
        if let Some(c) = self.registry().conns.get_mut(&(self.owner, id)) {
            c.tools = capabilities(tools);
        }
    }

    /// Removes a connection; calls waiting on it fail.
    pub fn disconnect(&self, id: Uuid) {
        self.registry().disconnect(self.owner, id);
    }

    pub(crate) fn suspend(&self) {
        let mut registry = self.registry();
        registry.suspended.insert(self.owner);
        self.drop_matching(&mut registry, |_| true);
    }

    pub(crate) fn resume(&self) {
        self.registry().suspended.remove(&self.owner);
    }

    pub(crate) fn clear(&self) {
        self.drop_matching(&mut self.registry(), |_| true);
    }

    pub fn drop_session(&self, session: Uuid) {
        self.drop_matching(&mut self.registry(), |c| c.session == session);
    }

    fn drop_matching(&self, registry: &mut Registry, matches: impl Fn(&Conn) -> bool) {
        let ids: Vec<_> =
            registry.owned(self.owner).filter_map(|(id, c)| matches(c).then_some(*id)).collect();
        for id in ids {
            registry.disconnect(self.owner, id);
        }
    }

    pub fn result(&self, id: Uuid, call: Uuid, ok: bool, output: String) {
        if let Some(tx) =
            self.registry().conns.get_mut(&(self.owner, id)).and_then(|c| c.pending.remove(&call))
        {
            let _ = tx.send((ok, output));
        }
    }

    pub fn online(&self) -> Vec<OnlineDevice> {
        self.registry()
            .sorted(self.owner)
            .into_iter()
            .map(|(id, c)| OnlineDevice {
                id: *id,
                session: c.session,
                name: c.name.clone(),
                platform: c.platform.clone(),
                app_version: c.app_version.clone(),
                update_state: c.update_state.clone(),
                update_host: c.update_host.clone(),
                tools: c.tools.iter().map(|t| t.name.clone()).collect(),
            })
            .collect()
    }

    /// One `device_<tool>` spec per capability, with the devices offering it.
    pub fn prepare(&self, policy: &Policy) -> Vec<ToolSpec> {
        let registry = self.registry();
        let mut by_tool: BTreeMap<String, (DeviceTool, Vec<String>)> = BTreeMap::new();
        for (_, c) in registry.sorted(self.owner) {
            for t in &c.tools {
                if !allowed(policy, &format!("device_{}", t.name)) {
                    continue;
                }
                by_tool
                    .entry(t.name.clone())
                    .or_insert_with(|| (t.clone(), Vec::new()))
                    .1
                    .push(c.name.clone());
            }
        }
        let mut specs = Vec::new();
        if allowed(policy, "device_list") {
            specs.push(crate::agent::spec(
                "device_list",
                "List online devices with name, platform and available device_* tool names. Capabilities are enabled locally and only work while online.",
                json!({"type":"object","properties":{},"additionalProperties":false}),
            ));
        }
        for (name, (tool, devices)) in by_tool {
            let mut params = tool.parameters.clone();
            if !params.is_object() {
                params = json!({"type": "object", "properties": {}});
            }
            params["type"] = json!("object");
            if !params.get("properties").is_some_and(Value::is_object) {
                params["properties"] = json!({});
            }
            params["properties"]["device"] =
                json!({"type": "string", "enum": devices, "description": "Which device"});
            let mut required: Vec<Value> =
                params.get("required").and_then(Value::as_array).cloned().unwrap_or_default();
            required.retain(|r| r != "device");
            required.insert(0, json!("device"));
            params["required"] = Value::Array(required);
            specs.push(ToolSpec {
                kind: "function",
                function: FunctionSpec {
                    name: format!("device_{name}"),
                    description: format!("{} (runs on the user's device)", tool.description),
                    parameters: params,
                },
            });
        }
        specs
    }

    // Do not serialize OnlineDevice: session, connection and updater details are private.
    fn list(&self, policy: &Policy) -> Value {
        let registry = self.registry();
        Value::Array(
            registry
                .sorted(self.owner)
                .into_iter()
                .map(|(_, c)| {
                    let tools: Vec<_> = c
                        .tools
                        .iter()
                        .map(|t| format!("device_{}", t.name))
                        .filter(|name| allowed(policy, name))
                        .collect();
                    json!({"name":c.name,"platform":c.platform,"tools":tools})
                })
                .collect(),
        )
    }

    pub fn is_device_tool(name: &str) -> bool {
        name.starts_with("device_")
    }

    /// Handle discovery locally; forward only actual device capabilities.
    pub async fn call(&self, name: &str, args: &Value, policy: &Policy) -> Result<String> {
        if !allowed(policy, name) {
            bail!("the user's policy does not allow {name}");
        }
        if name == "device_list" {
            return Ok(self.list(policy).to_string());
        }
        let tool = name.strip_prefix("device_").context("not a device tool")?;
        let device = args.get("device").and_then(Value::as_str).context("device is required")?;
        let mut arguments = args.clone();
        if let Some(o) = arguments.as_object_mut() {
            o.remove("device");
        }
        let call = Uuid::new_v4();
        let (tx_done, rx_done) = oneshot::channel();
        let (conn, tx) = {
            let mut registry = self.registry();
            let Some(((_, id), c)) = registry
                .conns
                .range_mut((self.owner, Uuid::nil())..=(self.owner, Uuid::max()))
                .find(|(_, c)| c.name == device)
            else {
                bail!("{device} is not online");
            };
            if !c.tools.iter().any(|t| t.name == tool) {
                bail!("{device} does not offer {tool} (the user turned it off)");
            }
            c.pending.insert(call, tx_done);
            (*id, c.tx.clone())
        };
        let guard = CancelOnDrop { devices: self, conn, call, tx: tx.clone(), done: false };
        tx.send(CoreToDevice::Call { id: call, tool: tool.into(), arguments })
            .await
            .map_err(|_| anyhow::anyhow!("{device} went offline"))?;
        let result = tokio::time::timeout(CALL_TIMEOUT, rx_done).await;
        let mut guard = guard;
        guard.done = true;
        match result {
            Ok(Ok((true, out))) => Ok(out),
            Ok(Ok((false, err))) => bail!("{err}"),
            Ok(Err(_)) => bail!("{device} went offline"),
            Err(_) => {
                guard.done = false;
                bail!("{device} did not answer within {}s", CALL_TIMEOUT.as_secs())
            }
        }
    }
}

/// A call abandoned (turn stopped, timeout) is cancelled on the device and
/// forgotten here.
struct CancelOnDrop<'a> {
    devices: &'a Devices,
    conn: Uuid,
    call: Uuid,
    tx: mpsc::Sender<CoreToDevice>,
    done: bool,
}

impl Drop for CancelOnDrop<'_> {
    fn drop(&mut self) {
        if self.done {
            return;
        }
        if let Some(c) = self.devices.registry().conns.get_mut(&(self.devices.owner, self.conn)) {
            c.pending.remove(&self.call);
        }
        let _ = self.tx.try_send(CoreToDevice::Cancel { id: self.call });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tool(name: &str) -> DeviceTool {
        DeviceTool { name: name.into(), description: "d".into(), parameters: json!({"type": "object"}) }
    }

    #[test]
    fn suspension_drops_devices_and_rejects_late_connections() {
        let d = Devices::default();
        let connect = || {
            let (tx, rx) = mpsc::channel(1);
            d.connect((Uuid::new_v4(), "PC"), "web".into(), String::new(), None, vec![], tx);
            rx
        };
        let (a, b) = (connect(), connect());
        d.suspend();
        assert!(a.is_closed() && b.is_closed() && connect().is_closed());
        assert!(d.online().is_empty());
        d.resume();
        assert!(!connect().is_closed());
    }

    #[test]
    fn updates_target_only_an_advertising_online_connection() {
        let d = Devices::default();
        let session = Uuid::new_v4();
        let (tx, mut rx) = mpsc::channel(1);
        let id = d.connect((session, "PC"), "windows".into(), "1.0".into(), Some("idle".into()), vec![], tx);
        let (other, mut other_rx) = mpsc::channel(1);
        let legacy = d.connect((session, "PC"), "web".into(), String::new(), None, vec![], other);
        assert_eq!(d.prepare(&Policy::default()).len(), 1);
        assert!(d.request_update(session).is_err());
        assert!(d.request_update(legacy).is_err());
        d.request_update(id).unwrap();
        assert!(d.request_update(id).is_err(), "queue full");
        assert!(matches!(rx.try_recv(), Ok(CoreToDevice::RequestUpdate)));
        assert!(other_rx.try_recv().is_err());
        d.set_update_state(id, "checking".into());
        let online = d.online();
        let device = online.iter().find(|o| o.id == id).unwrap();
        assert_eq!(device.app_version, "1.0");
        assert_eq!(device.update_state.as_deref(), Some("checking"));
        let web = online.iter().find(|o| o.id == legacy).unwrap();
        assert!(json!(web).get("update_state").is_none());
        d.drop_session(session);
        assert!(d.request_update(id).is_err());
    }

    #[tokio::test]
    async fn discovery_is_live_sorted_minimal_and_policy_filtered() {
        let d = Devices::default();
        let mut policy = Policy::default();
        let specs = d.prepare(&policy);
        assert_eq!(specs[0].function.name, "device_list");
        assert_eq!(d.call("device_list", &json!({}), &policy).await.unwrap(), "[]");
        let (tx, mut rx) = mpsc::channel(1);
        let id = d.connect(
            (Uuid::new_v4(), "Z"),
            "android".into(),
            "1".into(),
            Some("idle".into()),
            vec![tool("list"), tool("z"), tool("a"), tool("a"), tool("location")],
            tx.clone(),
        );
        d.connect((Uuid::new_v4(), "A"), "web".into(), String::new(), None, vec![tool("list")], tx);
        policy.rules.insert("device_loc*".into(), Decision::Deny);
        let specs = d.prepare(&policy);
        assert_eq!(
            specs.iter().map(|s| s.function.name.as_str()).collect::<Vec<_>>(),
            ["device_list", "device_a", "device_z"]
        );
        let result = d.call("device_list", &json!({}), &policy).await.unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&result).unwrap(),
            json!([
                {"name":"A","platform":"web","tools":[]},
                {"name":"Z","platform":"android","tools":["device_a","device_z"]}
            ])
        );
        assert!(d.call("device_location", &json!({"device":"Z"}), &policy).await.is_err());
        d.set_tools(id, vec![tool("list")]);
        assert_eq!(d.prepare(&policy).len(), 1);
        assert!(d.list(&policy)[1]["tools"].as_array().unwrap().is_empty());
        policy.rules.insert("device_*".into(), Decision::Deny);
        assert!(d.prepare(&policy).is_empty());
        assert!(d.call("device_list", &json!({}), &policy).await.is_err());
        assert!(rx.try_recv().is_err());
    }

    #[tokio::test]
    async fn names_specs_and_calls() {
        let d = Devices::default();
        let (tx1, mut rx1) = mpsc::channel(4);
        let (tx2, _rx2) = mpsc::channel(4);
        let a = d.connect(
            (Uuid::new_v4(), "Pixel"),
            "android".into(),
            String::new(),
            None,
            vec![tool("location"), tool("Bad-Name")],
            tx1,
        );
        d.connect(
            (Uuid::new_v4(), "pixel"),
            "android".into(),
            String::new(),
            None,
            vec![tool("location")],
            tx2,
        );
        let names: Vec<String> = d.online().into_iter().map(|o| o.name).collect();
        assert_eq!(names, ["Pixel", "pixel 2"]);
        let mut policy = Policy::default();
        policy.rules.insert("device_location".into(), Decision::Deny);
        assert!(d.call("device_location", &json!({"device":"Pixel"}), &policy).await.is_err());
        policy::apply_agent(&mut policy, &[("device_location".into(), Decision::Auto)].into());
        let specs = d.prepare(&policy);
        assert_eq!(specs.len(), 2, "invalid names are dropped, same tools merge");
        assert_eq!(specs[1].function.name, "device_location");
        assert_eq!(specs[1].function.parameters["required"][0], "device");
        assert_eq!(specs[1].function.parameters["properties"]["device"]["enum"], json!(names));

        let d2 = d.clone();
        let answer = tokio::spawn(async move {
            if let Some(CoreToDevice::Call { id, tool, .. }) = rx1.recv().await {
                assert_eq!(tool, "location");
                d2.result(a, id, true, "here".into());
            }
        });
        assert_eq!(d.call("device_location", &json!({"device": "Pixel"}), &policy).await.unwrap(), "here");
        answer.await.unwrap();
        assert!(d.call("device_location", &json!({"device": "Nope"}), &policy).await.is_err());
        d.set_tools(a, vec![]);
        let e = d.call("device_location", &json!({"device": "Pixel"}), &policy).await.unwrap_err();
        assert!(e.to_string().contains("turned it off"));
    }
}
