use anyhow::Result;
use env_hub::Environments;
use unum_proto::hub::{CreateEnvRequest, EnvDetails, EnvEnabled};
use uuid::Uuid;

#[tokio::test]
async fn rejects_non_postgres_without_local_state() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let dir = tmp.path().join("unused");
    for url in [
        #[cfg(not(feature = "test-postgres"))]
        None,
        Some(""),
        Some("file:///invalid/hub"),
        Some("mysql://invalid/hub"),
    ] {
        let Err(err) = Environments::open(dir.clone(), url).await else {
            panic!("accepted non-PostgreSQL configuration");
        };
        assert_eq!(err.to_string(), "hub PostgreSQL URL required");
        assert!(!dir.exists());
    }
    Ok(())
}

#[tokio::test]
async fn postgres_reopen_preserves_scoped_pairings() -> Result<()> {
    let url = unum_test_db::fresh().await?;
    let tmp = tempfile::tempdir()?;
    let dir = tmp.path().join("unused");
    let fresh = tmp.path().join("fresh");
    let owner = Uuid::new_v4();
    let request = CreateEnvRequest { name: "desktop".into(), wsl: None };
    {
        let hub = Environments::open(dir.clone(), Some(&url)).await?;
        hub.create(&request).await?;
        let other = hub.scoped(owner);
        other.create(&request).await?;
        other
            .set_details(
                &request.name,
                EnvDetails { display_name: "개발".into(), description: "Builds".into() },
            )
            .await?;
        other.set_enabled(&request.name, &EnvEnabled { enabled: false }).await?;
    }
    let hub = Environments::open(fresh.clone(), Some(&url)).await?;
    assert!(hub.get(&request.name).await?.enabled);
    let other = hub.scoped(owner);
    assert!(other.list().await?.is_empty());
    let saved = other.all().await?;
    assert_eq!(saved.len(), 1);
    assert_eq!(saved[0].display_name, "개발");
    assert_eq!(saved[0].description, "Builds");
    assert!(!saved[0].enabled);
    assert!(!dir.exists() && !fresh.exists());
    Ok(())
}
