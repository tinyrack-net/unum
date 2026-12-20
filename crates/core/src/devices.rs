//! Online devices and their capabilities (see `unum_proto::device`).
//!
//! Each app connection registers here with the tools the user turned on. The
//! agent gets `device_<tool>` tools built from whatever is online at the start
//! of a turn; a call goes to the named device and waits for its answer.

use std::{
    collections::{BTreeMap, HashMap},
    sync::{Arc, Mutex},
    time::Duration,
};

use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use tokio::sync::{mpsc, oneshot};
use unum_proto::device::{CoreToDevice, DeviceTool, OnlineDevice};
use uuid::Uuid;

use crate::llm::{FunctionSpec, ToolSpec};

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
    pending: HashMap<Uuid, oneshot::Sender<(bool, String)>>,
}

#[derive(Clone, Default)]
pub struct Devices {
    conns: Arc<Mutex<BTreeMap<Uuid, Conn>>>,
}

/// Device tools of one turn.
pub struct DeviceTurn {
    pub specs: Vec<ToolSpec>,
    /// Lines for the system prompt.
    pub prompt: String,
}

impl Devices {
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
        let mut conns = self.conns.lock().unwrap();
        // Names must be unique for the agent: a second "Pixel" becomes "Pixel 2".
        let base = session_name.trim();
        let base = if base.is_empty() { "device" } else { base };
        let mut name = base.to_string();
        let mut n = 2;
        while conns.values().any(|c| c.name.eq_ignore_ascii_case(&name)) {
            name = format!("{base} {n}");
            n += 1;
        }
        let tools = tools.into_iter().filter(|t| unum_proto::device::valid_tool_name(&t.name)).collect();
        conns.insert(
            id,
            Conn {
                session,
                name,
                platform,
                app_version,
                update_state,
                update_host: None,
                tools,
                tx,
                pending: HashMap::new(),
            },
        );
        id
    }

    pub fn set_update_host(&self, id: Uuid, environment: Option<String>) {
        if let Some(c) = self.conns.lock().unwrap().get_mut(&id) {
            c.update_host = environment;
        }
    }

    pub fn set_update_state(&self, id: Uuid, state: String) {
        if let Some(c) = self.conns.lock().unwrap().get_mut(&id) {
            c.update_state = Some(state);
        }
    }

    /// Queue only; never wait for an updater or expose it as an agent tool.
    pub fn request_update(&self, id: Uuid) -> Result<()> {
        let conns = self.conns.lock().unwrap();
        let c = conns.get(&id).context("device is not online")?;
        if c.update_state.is_none() {
            bail!("device does not offer updates");
        }
        c.tx.try_send(CoreToDevice::RequestUpdate).context("could not queue device update")
    }

    pub fn set_tools(&self, id: Uuid, tools: Vec<DeviceTool>) {
        if let Some(c) = self.conns.lock().unwrap().get_mut(&id) {
            c.tools = tools.into_iter().filter(|t| unum_proto::device::valid_tool_name(&t.name)).collect();
        }
    }

    /// Removes a connection; calls waiting on it fail.
    pub fn disconnect(&self, id: Uuid) {
        if let Some(c) = self.conns.lock().unwrap().remove(&id) {
            for (_, tx) in c.pending {
                let _ = tx.send((false, "the device went offline".into()));
            }
        }
    }

    /// Drops every connection of a revoked session.
    pub fn drop_session(&self, session: Uuid) {
        let ids: Vec<Uuid> = self
            .conns
            .lock()
            .unwrap()
            .iter()
            .filter(|(_, c)| c.session == session)
            .map(|(k, _)| *k)
            .collect();
        for id in ids {
            self.disconnect(id);
        }
    }

    pub fn result(&self, id: Uuid, call: Uuid, ok: bool, output: String) {
        if let Some(tx) = self.conns.lock().unwrap().get_mut(&id).and_then(|c| c.pending.remove(&call)) {
            let _ = tx.send((ok, output));
        }
    }

    pub fn online(&self) -> Vec<OnlineDevice> {
        self.conns
            .lock()
            .unwrap()
            .iter()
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
    pub fn prepare(&self, available: impl Fn(&str) -> bool) -> DeviceTurn {
        let conns = self.conns.lock().unwrap();
        let mut by_tool: BTreeMap<String, (DeviceTool, Vec<String>)> = BTreeMap::new();
        for c in conns.values() {
            for t in &c.tools {
                if !available(&format!("device_{}", t.name)) {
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
        let prompt = if conns.is_empty() {
            String::new()
        } else {
            let mut s = String::from(
                "\n\nThe user's devices online now (device_* tools run on them, only while they are online):\n",
            );
            for c in conns.values() {
                let tools: Vec<&str> = c
                    .tools
                    .iter()
                    .filter(|t| available(&format!("device_{}", t.name)))
                    .map(|t| t.name.as_str())
                    .collect();
                s += &format!(
                    "- {} ({}): {}\n",
                    c.name,
                    c.platform,
                    if tools.is_empty() { "no capabilities turned on".to_string() } else { tools.join(", ") }
                );
            }
            s
        };
        DeviceTurn { specs, prompt }
    }

    pub fn is_device_tool(name: &str) -> bool {
        name.starts_with("device_")
    }

    /// Runs `device_<tool>` on the device named in `args.device`.
    pub async fn call(&self, name: &str, args: &Value) -> Result<String> {
        let tool = name.strip_prefix("device_").context("not a device tool")?;
        let device = args.get("device").and_then(Value::as_str).context("device is required")?;
        let mut arguments = args.clone();
        if let Some(o) = arguments.as_object_mut() {
            o.remove("device");
        }
        let call = Uuid::new_v4();
        let (tx_done, rx_done) = oneshot::channel();
        let (conn, tx) = {
            let mut conns = self.conns.lock().unwrap();
            let Some((id, c)) = conns.iter_mut().find(|(_, c)| c.name == device) else {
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
        if let Some(c) = self.devices.conns.lock().unwrap().get_mut(&self.conn) {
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
    fn updates_target_only_an_advertising_online_connection() {
        let d = Devices::default();
        let session = Uuid::new_v4();
        let (tx, mut rx) = mpsc::channel(1);
        let id = d.connect((session, "PC"), "windows".into(), "1.0".into(), Some("idle".into()), vec![], tx);
        let (other, mut other_rx) = mpsc::channel(1);
        let legacy = d.connect((session, "PC"), "web".into(), String::new(), None, vec![], other);
        assert!(d.prepare(|_| true).specs.is_empty());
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
        assert!(names.contains(&"Pixel".into()) && names.contains(&"pixel 2".into()));
        let denied = d.prepare(|_| false);
        assert!(denied.specs.is_empty() && !denied.prompt.contains("location"));
        let turn = d.prepare(|_| true);
        assert_eq!(turn.specs.len(), 1, "invalid names are dropped, same tools merge");
        assert_eq!(turn.specs[0].function.name, "device_location");
        assert_eq!(turn.specs[0].function.parameters["required"][0], "device");

        let d2 = d.clone();
        let answer = tokio::spawn(async move {
            if let Some(CoreToDevice::Call { id, tool, .. }) = rx1.recv().await {
                assert_eq!(tool, "location");
                d2.result(a, id, true, "here".into());
            }
        });
        assert_eq!(d.call("device_location", &json!({"device": "Pixel"})).await.unwrap(), "here");
        answer.await.unwrap();
        assert!(d.call("device_location", &json!({"device": "Nope"})).await.is_err());
        d.set_tools(a, vec![]);
        let e = d.call("device_location", &json!({"device": "Pixel"})).await.unwrap_err();
        assert!(e.to_string().contains("turned it off"));
    }
}
