//! Requires dedicated TEST_CDP on this process's loopback interface.

use std::{env, sync::Arc};

use anyhow::Result;
use browser_hub::{Services, Session};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::{TcpListener, TcpStream},
};
use unum_proto::browser::Action;

async fn respond(stream: TcpStream) -> Result<()> {
    let mut lines = BufReader::new(stream).lines();
    let Some(request) = lines.next_line().await? else { return Ok(()) };
    let mut cookie = "absent";
    while let Some(line) = lines.next_line().await? {
        if line.is_empty() {
            break;
        }
        if let Some((name, value)) = line.split_once(':')
            && name.eq_ignore_ascii_case("cookie")
        {
            for pair in value.split(';').map(str::trim) {
                cookie = match pair {
                    "switch_id=chrome" => "chrome",
                    "switch_id=second" => "second",
                    _ if pair.starts_with("switch_id=") => "unexpected",
                    _ => continue,
                };
            }
        }
    }

    // Observe the incoming cookie on the server and the original storage value
    // in the page's first script, before replacing either for the next visit.
    let (header, write) = match request.split_whitespace().nth(1) {
        Some("/chrome") => (
            "Set-Cookie: switch_id=chrome; HttpOnly; Path=/\r\n",
            "localStorage.setItem('switch', 'chrome');",
        ),
        Some("/second") => (
            "Set-Cookie: switch_id=second; HttpOnly; Path=/\r\n",
            "localStorage.setItem('switch', 'second');",
        ),
        _ => ("", ""),
    };
    let response = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nCache-Control: no-store\r\n{header}Connection: close\r\n\r\n\
         <!doctype html><link rel=icon href=data:,><body><script>
         const previous = localStorage.getItem('switch') ?? 'absent';
         document.title = 'cookie={cookie} storage=' + previous + ' visible=' + document.cookie;
         {write}
         </script>"
    );
    lines.into_inner().into_inner().write_all(response.as_bytes()).await?;
    Ok(())
}

async fn visit(services: &Arc<Services>, url: String, expected: &str) -> Result<()> {
    let session = Session::open(services.clone()).await?;
    let page = session.act(Action::Navigate { url }).await;
    session.close().await;
    let page = page?;
    assert_eq!(page.title, format!("cookie={expected} storage={expected} visible="), "{}", page.url);
    Ok(())
}

#[tokio::test]
#[ignore = "requires dedicated TEST_CDP"]
async fn browser_state_survives_new_contexts_until_reset() -> Result<()> {
    let cdp = env::var("TEST_CDP")?;
    let dir = tempfile::tempdir()?;
    let (_, vault) = vault::Vault::open(dir.path().into(), None, None).await?;
    let vault = vault.profile(uuid::Uuid::from_u128(1));
    let chrome = Arc::new(Services::new(cdp, vault.clone()));

    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let origin = format!("http://{}", listener.local_addr()?);
    let fixture = tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            tokio::spawn(respond(stream));
        }
    });

    visit(&chrome, format!("{origin}/chrome"), "absent").await?;
    visit(&chrome, format!("{origin}/second"), "chrome").await?;
    visit(&chrome, format!("{origin}/check"), "second").await?;
    vault.reset().await?;
    visit(&chrome, format!("{origin}/check"), "absent").await?;
    fixture.abort();
    Ok(())
}

#[tokio::test]
#[ignore = "requires dedicated TEST_CDP"]
async fn offline_cdp_capture() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let (_, vault) = vault::Vault::open(dir.path().into(), None, None).await?;
    let vault = vault.profile(uuid::Uuid::from_u128(1));
    let service = Services::new(env::var("TEST_CDP")?, vault);
    let bundle = serde_json::json!({
        "internet":false, "html":"<button id='test'>Ready</button>",
        "css":"body {color: blue}",
        "js":"document.querySelector('button').onclick=()=>document.querySelector('button').textContent='Done'",
        "actions":[{"click":"#test"},{"expectText":"#test","value":"Done"}]
    });
    for (width, height, dark) in [(390, 844, false), (1440, 900, true)] {
        let (jpeg, info) = service
            .capsule_capture(bundle.clone(), width, height, dark, |_| async {
                anyhow::bail!("unexpected request")
            })
            .await?;
        assert_eq!(info["width"], width);
        assert_eq!(info["height"], height);
        assert_eq!(info["dark"], dark);
        assert_eq!(info["actionsOk"], true, "{info}");
        assert!(jpeg.starts_with("/9j/"));
    }
    Ok(())
}
