//! Real disposable worker with an isolated feed server and a fresh PG fixture.
use super::*;
use crate::{
    runtime::{pods::Access, refresh},
    test_app::TestApp,
};
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use unum_proto::pods::{PodHttpInput, PodPermission, PodRequest, RefreshState};

#[tokio::test]
#[ignore = "fresh tools/pg-capsule-fixture/fixture.py only"]
async fn native_radar_roundtrip() -> Result<()> {
    let url = std::env::var("UNUM_TEST_PG_CORE")?;
    ensure!(url.starts_with("postgres://core@localhost:") && url.contains("/lab?host=/tmp/unum-pg-"));
    crate::runtime::pg_store::configure(&url, None)?;
    let test = TestApp::open(&url, None).await?;
    let app = &test.app;
    let call = async |path: &str, body: Option<Value>| -> Result<Value> {
        let current = app.runtime.snapshot("radar").await?;
        let input = PodHttpInput {
            revision: 2,
            generation: Some(current.generation.rsplit(':').next().unwrap().parse()?),
            request: PodRequest {
                method: if body.is_some() { "POST" } else { "GET" }.into(),
                path: format!("/api/{path}"),
                content_type: body.as_ref().map(|_| "application/json".into()),
                body: body.map(|v| v.to_string()),
            },
        };
        let policy = app.store.policy().await?;
        let out = Box::pin(app.runtime.pod_http(app, "radar", input, Access::Owner(&policy))).await?;
        ensure!(out.response.status == 200, "{path} {} {}", out.response.status, out.response.body);
        Ok(serde_json::from_str(&out.response.body)?)
    };
    if std::env::var("UNUM_TEST_RADAR_STEP").as_deref() == Ok("after") {
        let result = call("search?saved=true&tag=watch", None).await?;
        assert_eq!(result["round"], 3);
        assert_eq!(result["items"].as_array().unwrap().len(), 1);
        assert_eq!(call("search", None).await?["items"].as_array().unwrap().len(), 44);
        assert!(access::load(app, "radar").await?.network.values().any(|v| v == "deny"));
        return Ok(());
    }
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let origin = format!("http://{}", listener.local_addr()?);
    let attempts = Arc::new(AtomicUsize::new(0));
    let hits = attempts.clone();
    let server = tokio::spawn(async move {
        for _ in 0..18 {
            let (mut socket, _) = listener.accept().await?;
            let mut data = Vec::new();
            while !data.ends_with(b"\r\n\r\n") {
                data.push(socket.read_u8().await?);
            }
            let req = std::str::from_utf8(&data)?;
            ensure!(!req.to_ascii_lowercase().contains("range:"));
            let feed = req.split_whitespace().nth(1).context("path")?.trim_start_matches('/');
            hits.fetch_add(1, Ordering::SeqCst);
            let atom = feed == "flutter";
            let count = if matches!(feed, "k8s" | "geek") { 12 } else { 10 };
            let mut body = String::from(if atom {
                "<feed xmlns='http://www.w3.org/2005/Atom'>"
            } else {
                "<rss><channel>"
            });
            if feed == "k8s" {
                body.push_str(&format!("<!--{}-->", "x".repeat(10 * 1024 * 1024)));
            }
            for i in 0..count {
                let item = format!("{feed}-{i}");
                if atom {
                    body.push_str(&format!(r#"<entry><id>{item}</id><title>공지 {item}</title><link href="https://example.test/{item}"/><summary>news</summary></entry>"#));
                } else {
                    body.push_str(&format!("<item><guid>{item}</guid><title><![CDATA[공지 {item}]]></title><link>https://example.test/{item}</link><description>news</description></item>"));
                }
            }
            body.push_str(if atom { "</feed>" } else { "</channel></rss>" });
            let status = if feed == "reject" { "413 Too Large" } else { "200 OK" };
            let size = body.len() + usize::from(feed == "broken");
            socket
                .write_all(
                    format!("HTTP/1.1 {status}\r\nContent-Length: {size}\r\nConnection: close\r\n\r\n{body}")
                        .as_bytes(),
                )
                .await?;
        }
        Ok::<_, anyhow::Error>(())
    });
    let mut files = BTreeMap::new();
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../tools/runtime-v2-capsules/radar");
    for name in [
        "capsule.json",
        "server.js",
        "radar.js",
        "collect.js",
        "search.js",
        "update.js",
        "public/app.html",
        "public/app.css",
        "public/app.js",
    ] {
        files.insert(name, std::fs::read_to_string(root.join(name))?);
    }
    let sources: Vec<_> = ["flutter", "broken", "k8s", "reject", "github", "geek"]
        .into_iter()
        .map(|id| json!({"id":id,"url":format!("{origin}/{id}")}))
        .collect();
    let payload = json!({"sources":sources});
    let mut manifest: Value = serde_json::from_str(&files["capsule.json"])?;
    ensure!(manifest["database"] == true);
    manifest["permissions"]["network"] = json!([origin]);
    manifest["tools"]["collect"]["fetch"] = json!([{"url":format!("{origin}/"),"methods":["GET"]}]);
    manifest["refresh"] = json!({"tool":"collect","args":payload});
    files.insert("capsule.json", manifest.to_string());
    app.runtime
        .put_pod(
            serde_json::from_value(json!({"id":"radar","title":"Radar","revision":0,"files":files}))?,
            false,
        )
        .await?;
    let mut grant = access::load(app, "radar").await?;
    grant.network.insert(origin.clone(), "allow".into());
    access::save(app, "radar", grant).await?;
    app.runtime
        .set_pod_permission(
            "radar",
            PodPermission {
                revision: 1,
                internet: false,
                browser: Some(true),
                personal_data: false,
                refresh: Some(true),
            },
            &app.store.policy().await?,
        )
        .await?;
    call("setup", Some(json!({}))).await?;
    for round in 1..=2 {
        let started = Instant::now();
        let report = call("collect", Some(payload.clone())).await?;
        println!("round {round} {:?}: {report}", started.elapsed());
        assert_eq!(report["round"], round);
        assert_eq!(report["failed"], 2);
        assert_eq!(report["inserted"], if round == 1 { 44 } else { 0 });
        if round == 1 {
            let items = call("search?q=k8s-5", None).await?;
            let item = &items["items"][0];
            assert!(item["title"].as_str().unwrap().contains("공지"));
            call("update", Some(json!({"id":item["id"],"saved":true,"tags":["watch"]}))).await?;
        }
    }
    refresh::start(app, "radar", 2, true).await?;
    tokio::time::timeout(Duration::from_secs(90), async {
        loop {
            let status = refresh::status(app, "radar", 2).await?;
            if status.state != RefreshState::Running {
                ensure!(status.state == RefreshState::Succeeded, "refresh: {status:?}");
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        Ok::<_, anyhow::Error>(())
    })
    .await??;
    tokio::time::timeout(Duration::from_secs(3), server).await???;
    let result = call("search?saved=true&tag=watch", None).await?;
    assert_eq!(result["items"].as_array().unwrap().len(), 1);
    assert_eq!(result["round"], 3);
    let mut grant = access::load(app, "radar").await?;
    grant.network.insert(origin, "deny".into());
    access::save(app, "radar", grant).await?;
    assert!(call("collect", Some(payload)).await.is_err());
    assert_eq!(attempts.load(Ordering::SeqCst), 18);
    assert_eq!(call("search", None).await?["round"], 3);
    Ok(())
}
