//! Run with dedicated loopback TEST_CDP and/or UNUM_TEST_BROWSER_HOST.
use anyhow::Result;
use browser_hub::{Services, Session};
use std::sync::Arc;
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::{TcpListener, TcpStream},
};
use unum_proto::browser::Action;

async fn fixture(stream: TcpStream) -> Result<()> {
    let mut stream = BufReader::new(stream);
    let mut line = String::new();
    if stream.read_line(&mut line).await? == 0 {
        return Ok(());
    }
    let name = match line.split_whitespace().nth(1) {
        Some("/a") => "a",
        Some("/b") => "b",
        _ => "other",
    };
    let mut cookie = false;
    loop {
        line.clear();
        if stream.read_line(&mut line).await? == 0 || line.trim().is_empty() {
            break;
        }
        cookie |= line.to_ascii_lowercase().starts_with("cookie: sid=active");
    }
    let response=format!(r#"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n<!doctype html><link rel=icon href=data:,><body>
    <script>
    const show=()=>document.title='{name} '+(document.cookie==='sid=active')+' '+(localStorage.user??'empty')+' '+(sessionStorage.tab??'new');
    show();document.title+=' request={cookie}';
    </script>
    <button onclick="document.cookie='sid=active; Path=/';localStorage.user='online';sessionStorage.tab='here';show()">Start</button>
    <button onclick="document.cookie='sid=; Max-Age=0; Path=/';localStorage.clear();show()">End</button>
    <button onclick="show()">Read</button>"#).replace("\\r\\n","\r\n");
    stream.write_all(response.as_bytes()).await?;
    Ok(())
}
async fn click(tab: &Session, button: &str) -> Result<String> {
    let page = tab.act(Action::Snapshot).await?;
    let id = page.elements.iter().find(|e| e.name == button).unwrap().r#ref;
    Ok(tab.act(Action::Click { r#ref: id }).await?.title)
}
async fn check(service: Arc<Services>) -> Result<()> {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let origin = format!("http://{}", listener.local_addr()?);
    let server = tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            tokio::spawn(fixture(stream));
        }
    });
    let nav = |name: &str| Action::Navigate { url: format!("{origin}/{name}") };
    let a = Session::open(service.clone()).await?;
    let b = a.sibling().await?;
    let isolated = Session::open(service.clone()).await?;
    let (first, second, _) = tokio::try_join!(a.act(nav("a")), b.act(nav("b")), isolated.act(nav("other")))?;
    assert_eq!(first.title, "a false empty new request=false");
    assert_eq!(second.title, "b false empty new request=false");
    assert_eq!(click(&a, "Start").await?, "a true online here");
    assert_eq!(click(&b, "Read").await?, "b true online new");
    assert_eq!(click(&isolated, "Read").await?, "other false empty new");
    isolated.close().await;
    a.close().await;
    assert!(a.act(Action::Snapshot).await.is_err());
    assert_eq!(click(&b, "Read").await?, "b true online new");
    b.close().await;
    let a = Session::open(service.clone()).await?;
    let b = a.sibling().await?;
    let (first, second) = tokio::try_join!(a.act(nav("a")), b.act(nav("b")))?;
    assert_eq!(first.title, "a true online new request=true");
    assert_eq!(second.title, "b true online new request=true");
    assert_eq!(click(&b, "End").await?, "b false empty new");
    assert_eq!(click(&a, "Read").await?, "a false empty new");
    let c = b.sibling().await?;
    assert_eq!(c.act(nav("a")).await?.title, "a false empty new request=false");
    tokio::join!(a.close(), b.close(), c.close());
    let fresh = Session::open(service).await?;
    assert_eq!(fresh.act(nav("b")).await?.title, "b false empty new request=false");
    fresh.close().await;
    server.abort();
    Ok(())
}
#[tokio::test]
#[ignore = "dedicated TEST_CDP"]
async fn shared_cdp_tabs() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let (_, vault) = vault::Vault::open(dir.path().into(), None, None).await?;
    let vault = vault.profile(uuid::Uuid::from_u128(1));
    check(Arc::new(Services::new(std::env::var("TEST_CDP")?, vault))).await
}
#[tokio::test]
#[ignore = "packaged UNUM_TEST_BROWSER_HOST and display"]
async fn shared_cef_tabs() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let (_, vault) = vault::Vault::open(dir.path().into(), None, None).await?;
    let vault = vault.profile(uuid::Uuid::from_u128(1));
    check(Arc::new(Services::embedded(std::env::var("UNUM_TEST_BROWSER_HOST")?.into(), vault))).await
}
