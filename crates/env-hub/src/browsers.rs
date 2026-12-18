//! Browser containers for browser-hub.
//!
//! Each browser is a stateless Chromium container on its own network that
//! only browser-hub joins, so pages cannot reach other browsers or any
//! internal service. Containers are removed when closed and on hub start;
//! login state lives in the vault, never here.

use std::collections::HashMap;

use agent_proto::browser::BrowserContainer;
use anyhow::{Context, Result};
use bollard::{
    Docker,
    models::{
        ContainerCreateBody, HostConfig, Ipam, IpamConfig, NetworkConnectRequest, NetworkCreateRequest,
        NetworkDisconnectRequest,
    },
    query_parameters::{
        CreateContainerOptionsBuilder, ListContainersOptionsBuilder, ListNetworksOptionsBuilder,
        RemoveContainerOptions,
    },
};
use tracing::{info, warn};
use uuid::Uuid;

pub struct Browsers {
    pub docker: Docker,
    pub image: String,
    pub runtime: String,
    /// Container name of browser-hub, joined to every browser network.
    pub hub_container: String,
    pub prefix: String,
    pub extra_hosts: Vec<String>,
    /// `a.b.c.0/24` to carve /28 browser networks from, or None for Docker's
    /// default pools (test stacks set it so many stacks fit on one host).
    pub subnet_pool: Option<[u8; 3]>,
}

/// The /28 subnets of a /24 pool, in order.
fn pool_subnets(pool: [u8; 3]) -> impl Iterator<Item = String> {
    (0..16u16).map(move |i| format!("{}.{}.{}.{}/28", pool[0], pool[1], pool[2], i * 16))
}

pub fn parse_pool(s: &str) -> Option<[u8; 3]> {
    let base = s.trim().strip_suffix(".0/24")?;
    let parts: Vec<u8> = base.split('.').map(|p| p.parse().ok()).collect::<Option<_>>()?;
    (parts.len() == 3).then(|| [parts[0], parts[1], parts[2]])
}

impl Browsers {
    fn label(&self) -> String {
        format!("{}.browser", self.prefix)
    }

    fn name(&self, id: Uuid) -> String {
        format!("{}-browser-{}", self.prefix, id.simple())
    }

    pub async fn create(&self, offline: bool) -> Result<BrowserContainer> {
        let id = Uuid::new_v4();
        let name = self.name(id);
        let labels = HashMap::from([(self.label(), id.to_string())]);
        self.create_network(&name, &labels, offline).await?;
        let started = async {
            let body = ContainerCreateBody {
                image: Some(self.image.clone()),
                hostname: Some("browser".into()),
                env: offline.then(|| vec!["AGENT_OFFLINE=1".into()]),
                labels: Some(labels),
                host_config: Some(HostConfig {
                    runtime: Some(self.runtime.clone()),
                    // Allow Chromium to create its own user namespaces, without
                    // disabling seccomp or granting CAP_SYS_ADMIN to the container.
                    security_opt: Some(vec![
                        "no-new-privileges:true".into(),
                        format!(
                            "seccomp={}",
                            std::fs::read_to_string("/usr/share/containers/seccomp.json")
                                .context("browser sandbox profile not installed")?
                        ),
                    ]),
                    network_mode: Some(name.clone()),
                    extra_hosts: (!offline && !self.extra_hosts.is_empty()).then(|| self.extra_hosts.clone()),
                    init: Some(true),
                    auto_remove: Some(true),
                    readonly_rootfs: Some(true),
                    tmpfs: Some(HashMap::from([
                        ("/tmp".to_string(), "rw,nosuid,size=1g".to_string()),
                        ("/home/browser".to_string(), "rw,nosuid,size=256m,uid=1000,gid=1000".to_string()),
                    ])),
                    shm_size: Some(512 * 1024 * 1024),
                    pids_limit: Some(1024),
                    memory: Some(2 * 1024 * 1024 * 1024),
                    ..Default::default()
                }),
                ..Default::default()
            };
            let opts = CreateContainerOptionsBuilder::new().name(&name).build();
            self.docker.create_container(Some(opts), body).await.context("create browser container")?;
            self.docker.start_container(&name, None).await.context("start browser container")?;
            self.docker
                .connect_network(
                    &name,
                    NetworkConnectRequest { container: self.hub_container.clone(), ..Default::default() },
                )
                .await
                .context("connect browser-hub to the browser network")?;
            anyhow::Ok(())
        }
        .await;
        if let Err(e) = started {
            self.remove(id).await;
            return Err(e);
        }
        info!(%id, "browser started");
        Ok(BrowserContainer { id, cdp_url: format!("http://{name}:9222") })
    }

    async fn create_network(
        &self,
        name: &str,
        labels: &HashMap<String, String>,
        offline: bool,
    ) -> Result<()> {
        let Some(pool) = self.subnet_pool else {
            self.docker
                .create_network(NetworkCreateRequest {
                    internal: Some(offline),
                    name: name.to_string(),
                    labels: Some(labels.clone()),
                    ..Default::default()
                })
                .await
                .context("create browser network")?;
            return Ok(());
        };
        // Take the first free /28; a subnet another browser holds makes the
        // create fail, so try the next one.
        let mut last = None;
        for subnet in pool_subnets(pool) {
            let req = NetworkCreateRequest {
                internal: Some(offline),
                name: name.to_string(),
                labels: Some(labels.clone()),
                ipam: Some(Ipam {
                    config: Some(vec![IpamConfig { subnet: Some(subnet), ..Default::default() }]),
                    ..Default::default()
                }),
                ..Default::default()
            };
            match self.docker.create_network(req).await {
                Ok(_) => return Ok(()),
                Err(e) => last = Some(e),
            }
        }
        Err(anyhow::anyhow!("no free browser subnet: {}", last.map(|e| e.to_string()).unwrap_or_default()))
    }

    /// Removes a browser and its network. Never fails: whatever is left is
    /// cleaned up on the next hub start.
    pub async fn remove(&self, id: Uuid) {
        let name = self.name(id);
        let opts = RemoveContainerOptions { force: true, ..Default::default() };
        let _ = self.docker.remove_container(&name, Some(opts)).await;
        let _ = self
            .docker
            .disconnect_network(
                &name,
                NetworkDisconnectRequest { container: self.hub_container.clone(), force: Some(true) },
            )
            .await;
        if let Err(e) = self.docker.remove_network(&name).await {
            warn!(%id, "could not remove browser network: {e}");
        }
    }

    /// Removes every browser left from before (they hold nothing).
    pub async fn sweep(&self) {
        let label = self.label();
        let filters = HashMap::from([("label".to_string(), vec![label.clone()])]);
        let opts = ListContainersOptionsBuilder::new().all(true).filters(&filters).build();
        for c in self.docker.list_containers(Some(opts)).await.unwrap_or_default() {
            if let Some(id) = c.labels.as_ref().and_then(|l| l.get(&label)).and_then(|v| v.parse().ok()) {
                self.remove(id).await;
            }
        }
        let opts = ListNetworksOptionsBuilder::new().filters(&filters).build();
        for n in self.docker.list_networks(Some(opts)).await.unwrap_or_default() {
            if let Some(id) = n.labels.as_ref().and_then(|l| l.get(&label)).and_then(|v| v.parse().ok()) {
                self.remove(id).await;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pools() {
        assert_eq!(parse_pool("10.241.3.0/24"), Some([10, 241, 3]));
        assert_eq!(parse_pool("10.241.3.0/16"), None);
        let all: Vec<String> = pool_subnets([10, 241, 3]).collect();
        assert_eq!(all.first().unwrap(), "10.241.3.0/28");
        assert_eq!(all.last().unwrap(), "10.241.3.240/28");
    }
}
