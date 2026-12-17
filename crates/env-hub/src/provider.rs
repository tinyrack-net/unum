//! Execution environment providers.
//!
//! A provider only manages the lifecycle of the machine that runs envd. All
//! operations inside the environment go through envd, so swapping a provider
//! never changes what the agent sees.

use std::collections::HashMap;

use agent_proto::Capability;
use anyhow::{Context, Result, bail};
use async_trait::async_trait;
use bollard::{
    Docker,
    errors::Error as DockerError,
    models::{
        ContainerConfig, ContainerCreateBody, HostConfig, RestartPolicy, RestartPolicyNameEnum,
        VolumeCreateRequest,
    },
    query_parameters::{
        CommitContainerOptions, CreateContainerOptionsBuilder, RemoveContainerOptions,
        RemoveImageOptions, RemoveVolumeOptions, RestartContainerOptions,
    },
};
use tracing::info;

use crate::registry::EnvRecord;

#[async_trait]
pub trait Provider: Send + Sync {
    /// Capabilities the provider adds on top of what envd reports.
    fn extra_capabilities(&self) -> Vec<Capability>;
    async fn ensure_running(&self, rec: &EnvRecord) -> Result<()>;
    async fn restart(&self, rec: &EnvRecord) -> Result<()>;
    /// Replaces the system layer with `image`, keeping /workspace.
    async fn recreate(&self, rec: &EnvRecord, image: &str) -> Result<()>;
    /// Returns the image reference of the new snapshot.
    async fn snapshot(&self, rec: &EnvRecord, label: &str) -> Result<String>;
    async fn destroy(&self, rec: &EnvRecord) -> Result<()>;
}

/// A machine that runs envd on its own (e.g. "My Computer"). The hub cannot
/// control its lifecycle.
pub struct NodeProvider;

#[async_trait]
impl Provider for NodeProvider {
    fn extra_capabilities(&self) -> Vec<Capability> {
        Vec::new()
    }
    async fn ensure_running(&self, _: &EnvRecord) -> Result<()> {
        Ok(())
    }
    async fn restart(&self, _: &EnvRecord) -> Result<()> {
        bail!("restart is not supported for node environments; restart envd on that machine")
    }
    async fn recreate(&self, _: &EnvRecord, _: &str) -> Result<()> {
        bail!("rollback and rebuild are not supported for node environments")
    }
    async fn snapshot(&self, _: &EnvRecord, _: &str) -> Result<String> {
        bail!("snapshots are not supported for node environments")
    }
    async fn destroy(&self, _: &EnvRecord) -> Result<()> {
        Ok(())
    }
}

pub struct DockerProvider {
    docker: Docker,
    network: String,
    envd_url: String,
}

impl DockerProvider {
    pub fn new(docker: Docker, network: String, envd_url: String) -> Self {
        Self {
            docker,
            network,
            envd_url,
        }
    }

    pub async fn runtimes(&self) -> Result<Vec<String>> {
        let info = self.docker.info().await.context("docker info")?;
        Ok(info.runtimes.unwrap_or_default().into_keys().collect())
    }

    fn container(name: &str) -> String {
        format!("agent-env-{name}")
    }

    fn volume(name: &str) -> String {
        format!("agent-env-{name}-workspace")
    }

    fn snapshot_repo(name: &str) -> String {
        format!("agent-snapshot/{name}")
    }

    async fn create_and_start(&self, rec: &EnvRecord, image: &str) -> Result<()> {
        let labels = HashMap::from([("agent.env".to_string(), rec.name.clone())]);
        self.docker
            .create_volume(VolumeCreateRequest {
                name: Some(Self::volume(&rec.name)),
                labels: Some(labels.clone()),
                ..Default::default()
            })
            .await
            .context("create workspace volume")?;

        let body = ContainerCreateBody {
            image: Some(image.to_string()),
            hostname: Some(rec.name.clone()),
            working_dir: Some("/workspace".into()),
            env: Some(vec![
                format!("ENVD_HUB_URL={}", self.envd_url),
                format!("ENVD_NAME={}", rec.name),
                format!("ENVD_TOKEN={}", rec.token),
                "ENVD_MODE=read-write".into(),
            ]),
            labels: Some(labels),
            host_config: Some(HostConfig {
                runtime: rec.runtime.clone(),
                binds: Some(vec![format!("{}:/workspace", Self::volume(&rec.name))]),
                network_mode: Some(self.network.clone()),
                init: Some(true),
                // Resource limits keep a runaway sandbox from taking the host
                // (and the agent) down with it. They are not a security boundary.
                pids_limit: Some(4096),
                memory: Some(4 * 1024 * 1024 * 1024),
                restart_policy: Some(RestartPolicy {
                    name: Some(RestartPolicyNameEnum::UNLESS_STOPPED),
                    ..Default::default()
                }),
                ..Default::default()
            }),
            ..Default::default()
        };
        let opts = CreateContainerOptionsBuilder::new()
            .name(&Self::container(&rec.name))
            .build();
        self.docker
            .create_container(Some(opts), body)
            .await
            .context("create container")?;
        self.docker
            .start_container(&Self::container(&rec.name), None)
            .await
            .context("start container")?;
        info!(env = %rec.name, %image, runtime = ?rec.runtime, "container started");
        Ok(())
    }

    async fn remove_container(&self, name: &str) -> Result<()> {
        let opts = RemoveContainerOptions {
            force: true,
            ..Default::default()
        };
        match self
            .docker
            .remove_container(&Self::container(name), Some(opts))
            .await
        {
            Ok(()) => Ok(()),
            Err(e) if is_not_found(&e) => Ok(()),
            Err(e) => Err(e).context("remove container"),
        }
    }
}

#[async_trait]
impl Provider for DockerProvider {
    fn extra_capabilities(&self) -> Vec<Capability> {
        vec![Capability::Snapshot, Capability::Rebuild]
    }

    async fn ensure_running(&self, rec: &EnvRecord) -> Result<()> {
        let image = rec
            .current_image
            .as_deref()
            .context("docker env without image")?;
        match self
            .docker
            .inspect_container(&Self::container(&rec.name), None)
            .await
        {
            Ok(c) => {
                let running = c.state.and_then(|s| s.running).unwrap_or(false);
                if !running {
                    self.docker
                        .start_container(&Self::container(&rec.name), None)
                        .await
                        .context("start container")?;
                }
                Ok(())
            }
            Err(e) if is_not_found(&e) => self.create_and_start(rec, image).await,
            Err(e) => Err(e).context("inspect container"),
        }
    }

    async fn restart(&self, rec: &EnvRecord) -> Result<()> {
        let opts = RestartContainerOptions {
            t: Some(5),
            ..Default::default()
        };
        match self
            .docker
            .restart_container(&Self::container(&rec.name), Some(opts))
            .await
        {
            Ok(()) => Ok(()),
            Err(e) if is_not_found(&e) => self.ensure_running(rec).await,
            Err(e) => Err(e).context("restart container"),
        }
    }

    async fn recreate(&self, rec: &EnvRecord, image: &str) -> Result<()> {
        self.remove_container(&rec.name).await?;
        self.create_and_start(rec, image).await
    }

    async fn snapshot(&self, rec: &EnvRecord, label: &str) -> Result<String> {
        let repo = Self::snapshot_repo(&rec.name);
        self.docker
            .commit_container(
                CommitContainerOptions {
                    container: Some(Self::container(&rec.name)),
                    repo: Some(repo.clone()),
                    tag: Some(label.to_string()),
                    comment: Some(format!("agent snapshot {label}")),
                    pause: true,
                    ..Default::default()
                },
                ContainerConfig::default(),
            )
            .await
            .context("commit container")?;
        Ok(format!("{repo}:{label}"))
    }

    async fn destroy(&self, rec: &EnvRecord) -> Result<()> {
        self.remove_container(&rec.name).await?;
        for label in &rec.snapshots {
            let image = format!("{}:{label}", Self::snapshot_repo(&rec.name));
            let opts = RemoveImageOptions {
                force: true,
                ..Default::default()
            };
            if let Err(e) = self.docker.remove_image(&image, Some(opts), None).await
                && !is_not_found(&e)
            {
                return Err(e).context("remove snapshot image");
            }
        }
        match self
            .docker
            .remove_volume(&Self::volume(&rec.name), None::<RemoveVolumeOptions>)
            .await
        {
            Ok(()) => Ok(()),
            Err(e) if is_not_found(&e) => Ok(()),
            Err(e) => Err(e).context("remove workspace volume"),
        }
    }
}

fn is_not_found(e: &DockerError) -> bool {
    matches!(
        e,
        DockerError::DockerResponseServerError {
            status_code: 404,
            ..
        }
    )
}

/// Image reference of a snapshot label.
pub fn snapshot_image(env: &str, label: &str) -> String {
    format!("{}:{label}", DockerProvider::snapshot_repo(env))
}
