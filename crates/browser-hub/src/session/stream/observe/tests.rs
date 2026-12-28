use super::*;
use tokio::time::timeout;

fn command(seal: &SalsaBox, seq: u64, input: StreamInput) -> Vec<u8> {
    at_origin(seal, seq, input, "")
}
fn at_origin(seal: &SalsaBox, seq: u64, input: StreamInput, origin: &str) -> Vec<u8> {
    let nonce = SalsaBox::generate_nonce(&mut OsRng);
    let body = serde_json::to_vec(&StreamCommand { seq, input, origin: origin.into() }).unwrap();
    [nonce.as_slice(), &seal.encrypt(&nonce, body.as_slice()).unwrap()].concat()
}

async fn event(seal: &SalsaBox, rx: &mut mpsc::Receiver<Vec<u8>>) -> Result<(StreamEvent, Vec<u8>)> {
    let bytes = timeout(Duration::from_secs(4), rx.recv()).await?.context("closed")?;
    let plain = seal.decrypt(Nonce::from_slice(&bytes[..24]), &bytes[24..]).unwrap();
    let end = 4 + u32::from_be_bytes(plain[..4].try_into()?) as usize;
    Ok((serde_json::from_slice(&plain[4..end])?, plain[end..].to_vec()))
}

#[tokio::test]
async fn only_ack_can_release_the_latest_frame() -> Result<()> {
    let server = SecretKey::generate(&mut OsRng);
    let client = SecretKey::generate(&mut OsRng);
    let seal = SalsaBox::new(&server.public_key(), &client);
    let (out, mut rx) = mpsc::channel(2);
    let (tx, input) = mpsc::channel(2);
    let (pictures, frames) = watch::channel(None);
    let channel = Channel { seal: SalsaBox::new(&client.public_key(), &server), seq: AtomicU64::new(0), out };
    let task = tokio::spawn(async move { relay(&channel, frames, input, 1).await });
    let send = |n| {
        pictures.send_replace(Some(Arc::new(Picture { width: 1, height: 1, jpeg: vec![n] })));
    };
    send(1);
    assert_eq!(event(&seal, &mut rx).await?.1, [1]);
    send(2);
    tokio::task::yield_now().await;
    assert!(rx.try_recv().is_err());
    pictures.send_replace(None);
    assert_eq!(event(&seal, &mut rx).await?, (StreamEvent::Protected { seq: 2 }, vec![]));
    send(3);
    send(4);
    tx.send(command(&seal, 2, StreamInput::Ack)).await?;
    assert_eq!(event(&seal, &mut rx).await?.1, [4]);
    tx.send(command(&seal, 3, StreamInput::Dialog { id: Uuid::new_v4(), accept: true, text: None })).await?;
    assert!(task.await?.is_err());
    Ok(())
}

#[tokio::test]
#[ignore = "requires dedicated Chrome TEST_CDP"]
async fn chromium_observer() -> Result<()> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let site = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let url = format!("http://{}/", site.local_addr()?);
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = site.accept().await {
            tokio::spawn(async move {
                let _ = stream.read(&mut [0; 4096]).await;
                let _=stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\n\r\n<body>safe</body>").await;
            });
        }
    });
    let dir = tempfile::tempdir()?;
    let (_, vault) = vault::Vault::open(dir.path().into(), None, None).await?;
    let vault = vault.profile(uuid::Uuid::from_u128(1));
    let session =
        Arc::new(Session::open(Arc::new(crate::Services::new(std::env::var("TEST_CDP")?, vault))).await?);
    session.act(unum_proto::browser::Action::Navigate { url }).await?;
    let used = *session.used.lock().unwrap();
    let (tx, input) = mpsc::channel(2);
    let (out, mut rx) = mpsc::channel(2);
    let copy = session.clone();
    let task = tokio::spawn(async move { copy.observe(input, out).await });
    let key = SecretKey::generate(&mut OsRng);
    let server: [u8; 32] = rx.recv().await.unwrap().try_into().unwrap();
    let seal = SalsaBox::new(&PublicKey::from(server), &key);
    tx.send([key.public_key().as_bytes().as_slice(), &command(&seal, 1, StreamInput::Watch)].concat())
        .await?;
    let first = event(&seal, &mut rx).await?.1;
    assert!(first.starts_with(&[255, 216]));
    let cdp = &session.shared.cdp;
    cdp.eval("document.body.style.background='red'").await?;
    tx.send(command(&seal, 2, StreamInput::Ack)).await?;
    assert_ne!(event(&seal, &mut rx).await?.1, first);
    cdp.eval("document.querySelectorAll=()=>[];document.body.innerHTML='<input type=password>'").await?;
    assert!(session.preview().await.is_err());
    assert!(matches!(event(&seal,&mut rx).await?,(StreamEvent::Protected{..},body) if body.is_empty()));
    cdp.eval("document.body.innerHTML='safe again'").await?;
    tx.send(command(&seal, 3, StreamInput::Ack)).await?;
    assert!(!event(&seal, &mut rx).await?.1.is_empty());
    session.mark_private().await?;
    assert!(event(&seal, &mut rx).await?.1.is_empty());
    assert!(session.preview().await.is_err());
    assert_eq!(*session.used.lock().unwrap(), used);
    let handoff = session.handoff().await?;
    timeout(Duration::from_secs(2), task).await???;
    assert!(session.subscribe().await.is_none());
    // A silent, unacknowledging controller is revoked on reconnect, and
    // cleanup of the original connection cannot stop its replacement.
    let device = Uuid::new_v4();
    let connect = || {
        let (tx, input) = mpsc::channel(2);
        let (out, rx) = mpsc::channel(4);
        let copy = session.clone();
        let task = tokio::spawn(async move { copy.stream(device, input, out).await });
        let key = SecretKey::generate(&mut OsRng);
        let seal = SalsaBox::new(&PublicKey::from(handoff.public_key), &key);
        let resize = StreamInput::Resize { width: 640, height: 480, scale: 1., touch: false };
        tx.try_send([key.public_key().as_bytes().as_slice(), &command(&seal, 1, resize)].concat()).unwrap();
        (tx, rx, seal, task)
    };
    let (_old_tx, mut old_rx, old_seal, old) = connect();
    event(&old_seal, &mut old_rx).await?;
    let (tx, mut rx, seal, control) = connect();
    assert!(timeout(Duration::from_secs(4), old).await??.is_err());
    while !matches!(event(&seal, &mut rx).await?.0, StreamEvent::Frame { .. }) {}
    tx.send(command(&seal, 2, StreamInput::Return)).await?;
    assert!(timeout(Duration::from_secs(4), control).await???);
    let (mut resumed, _) = session.subscribe().await.unwrap();
    timeout(Duration::from_secs(4), resumed.changed()).await??;
    assert!(resumed.borrow().is_none());
    session.discard().await;
    assert!(timeout(Duration::from_secs(4), resumed.wait_for(|_| false)).await?.is_err());
    Ok(())
}

#[tokio::test]
#[ignore = "requires dedicated Chrome TEST_CDP"]
async fn chromium_dialog_control() -> Result<()> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use unum_proto::browser::Action;
    let site = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let origin = format!("http://{}", site.local_addr()?);
    let url = format!("{origin}/private-path");
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = site.accept().await {
            tokio::spawn(async move {
                let _ = stream.read(&mut [0; 4096]).await;
                let _=stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\n\r\n<body><script>const input=prompt('question','hidden-default');document.title=input;document.body.textContent=input</script>").await;
            });
        }
    });
    let dir = tempfile::tempdir()?;
    let (_, vault) = vault::Vault::open(dir.path().into(), None, None).await?;
    let services = Arc::new(crate::Services::new(std::env::var("TEST_CDP")?, vault.profile(Uuid::new_v4())));
    let short = Duration::from_secs(4);
    for direct in [false, true] {
        let tab = Arc::new(Session::open(services.clone()).await?);
        let server = if direct {
            tab.direct_control().await?
        } else {
            assert!(timeout(short, tab.act(Action::Navigate { url: url.clone() })).await?.is_err());
            timeout(short, tab.handoff()).await??.public_key
        };
        let (tx, input) = mpsc::channel(8);
        let (out, mut rx) = mpsc::channel(8);
        let copy = tab.clone();
        let task = tokio::spawn(async move { copy.stream(Uuid::new_v4(), input, out).await });
        let key = SecretKey::generate(&mut OsRng);
        let seal = SalsaBox::new(&PublicKey::from(server), &key);
        let resize = StreamInput::Resize { width: 640, height: 480, scale: 1., touch: false };
        tx.send([key.public_key().as_bytes().as_slice(), &command(&seal, 1, resize)].concat()).await?;
        if direct {
            tx.send(command(&seal, 2, StreamInput::Navigate { url: url.clone() })).await?;
        }
        let dialog = timeout(short, async {
            loop {
                if let StreamEvent::Dialog { dialog: Some(d), message, .. } = event(&seal, &mut rx).await?.0 {
                    ensure!(
                        message == "question" && d.origin == origin && d.kind == "prompt",
                        "invalid owner message"
                    );
                    break Ok::<_, anyhow::Error>(d);
                }
            }
        })
        .await??;
        assert!(tab.answer_dialog(dialog.id, false).await.is_err());
        let answer = |id, text: &str| StreamInput::Dialog { id, accept: true, text: Some(text.into()) };
        tx.send(at_origin(&seal, 3, answer(dialog.id, "wrong-site"), "https://wrong.test")).await?;
        tx.send(at_origin(&seal, 4, answer(Uuid::new_v4(), "wrong-id"), &origin)).await?;
        tx.send(at_origin(&seal, 5, answer(dialog.id, "private-answer"), &origin)).await?;
        timeout(short, async {
            loop {
                if let StreamEvent::Dialog { dialog: None, message, .. } = event(&seal, &mut rx).await?.0 {
                    ensure!(message.is_empty(), "unexpected message");
                    break Ok::<_, anyhow::Error>(());
                }
            }
        })
        .await??;
        assert!(tab.dialog().is_none());
        assert!(tab.shared.cdp.eval("document.title==='private-answer'").await? == true);
        if direct {
            tx.send(command(&seal, 6, StreamInput::Reload)).await?;
            timeout(short, tab.interrupted(1)).await?;
            assert_eq!(tab.dialog_revision(), 2);
            assert_ne!(tab.dialog().unwrap().id, dialog.id);
            timeout(short, tab.discard()).await?;
            assert!(timeout(short, task).await??.is_err());
        } else {
            tx.send(command(&seal, 6, StreamInput::Return)).await?;
            assert!(timeout(short, task).await???);
            assert!(tab.preview().await.is_err() && tab.document().await.is_err());
            let view = tab.act(Action::Snapshot).await?;
            assert!(!format!("{view:?}").contains("private-answer"));
            tab.discard().await;
        }
    }
    Ok(())
}

#[tokio::test]
#[ignore = "requires dedicated Chrome TEST_CDP"]
async fn chromium_owner_navigation() -> Result<()> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let site = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let origin = format!("http://{}", site.local_addr()?);
    let redirect = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let start = format!("http://{}/admin", redirect.local_addr()?);
    let location = format!("HTTP/1.1 302 Found\r\nLocation: {origin}/login\r\nConnection: close\r\n\r\n");
    tokio::spawn(async move {
        while let Ok((mut socket, _)) = redirect.accept().await {
            let _ = socket.read(&mut [0; 4096]).await;
            let _ = socket.write_all(location.as_bytes()).await;
        }
    });
    tokio::spawn(async move {
        while let Ok((mut socket, _)) = site.accept().await {
            tokio::spawn(async move {
                let mut bytes = [0; 4096];
                let _ = socket.read(&mut bytes).await;
                let page = if bytes.starts_with(b"GET /login ") {
                    "<input type=password autofocus value=synthetic>"
                } else {
                    "<iframe srcdoc='ordinary'></iframe><canvas></canvas><video></video><div contenteditable>editor</div><input type=search value=query>"
                };
                let _ = socket
                    .write_all(
                        format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\n\r\n{page}"
                        )
                        .as_bytes(),
                    )
                    .await;
            });
        }
    });
    let dir = tempfile::tempdir()?;
    let (_, vault) = vault::Vault::open(dir.path().into(), None, None).await?;
    let services = Arc::new(crate::Services::new(std::env::var("TEST_CDP")?, vault.profile(Uuid::new_v4())));
    for direct in [false, true] {
        let tab = Arc::new(Session::open(services.clone()).await?);
        let server = if direct {
            tab.direct_control().await?
        } else {
            let handoff = tab.handoff().await?;
            assert!(handoff.origin.is_empty());
            handoff.public_key
        };
        let (tx, input) = mpsc::channel(8);
        let (out, mut rx) = mpsc::channel(16);
        let copy = tab.clone();
        let task = tokio::spawn(async move { copy.stream(Uuid::new_v4(), input, out).await });
        let key = SecretKey::generate(&mut OsRng);
        let seal = SalsaBox::new(&PublicKey::from(server), &key);
        let resize = StreamInput::Resize { width: 640, height: 480, scale: 1., touch: false };
        tx.send([key.public_key().as_bytes().as_slice(), &command(&seal, 1, resize)].concat()).await?;
        tx.send(command(&seal, 2, StreamInput::ServiceWorkers { enabled: true })).await?;
        loop {
            if let StreamEvent::ServiceWorkers { enabled, .. } = event(&seal, &mut rx).await?.0 {
                assert_eq!(enabled, direct);
                break;
            }
        }
        if !direct {
            tx.send(command(&seal, 3, StreamInput::Return)).await?;
            while !matches!(event(&seal, &mut rx).await?.0, StreamEvent::ReturnRefused { .. }) {}
        }
        let nav = |url: &str| StreamInput::Navigate { url: url.to_owned() };
        tx.send(at_origin(&seal, 4, nav(&start), "https://stale.invalid")).await?;
        while !matches!(event(&seal, &mut rx).await?.0, StreamEvent::NavigationFailed { .. }) {}
        tx.send(command(&seal, 5, nav(&start))).await?;
        while !matches!(event(&seal,&mut rx).await?.0, StreamEvent::Page{origin:ref o,..} if o==&origin) {}
        assert!(tab.preview().await.is_err() && tab.subscribe().await.is_none());
        if direct {
            // Offers disclose only the origin. A dismissed ID cannot answer a later offer.
            let cdp = &tab.shared.cdp;
            cdp.eval("window.open('/dismiss?private=first');window.open('/accepted?private=second')").await?;
            let first = popup_event(&seal, &mut rx, &origin).await?.context("missing offer")?;
            let answer = |seq, id, open| at_origin(&seal, seq, StreamInput::Popup { id, open }, &origin);
            tx.send(answer(6, first, false)).await?;
            assert!(popup_event(&seal, &mut rx, "").await?.is_none());
            let second = popup_event(&seal, &mut rx, &origin).await?.context("missing offer")?;
            assert_ne!(first, second);
            assert_eq!(cdp.eval("location.pathname").await?, "/login");
            tx.send(answer(7, first, true)).await?;
            tx.send(answer(8, second, true)).await?;
            assert!(popup_event(&seal, &mut rx, "").await?.is_none());
            {
                let _busy = timeout(Duration::from_secs(4), tab.busy.lock()).await?;
                assert_eq!(cdp.eval("location.pathname").await?, "/accepted");
            }
            tab.discard().await;
            assert!(task.await?.is_err());
            continue;
        }
        tx.send(command(&seal, 6, StreamInput::Return)).await?;
        while !matches!(event(&seal, &mut rx).await?.0, StreamEvent::ReturnRefused { .. }) {}
        tx.send(at_origin(&seal, 7, nav("http://127.0.0.1:1/"), &origin)).await?;
        while !matches!(event(&seal, &mut rx).await?.0, StreamEvent::NavigationFailed { .. }) {}
        while !matches!(event(&seal,&mut rx).await?.0, StreamEvent::Page{origin,..} if origin.is_empty()) {}
        tx.send(command(&seal, 8, StreamInput::Return)).await?;
        while !matches!(event(&seal, &mut rx).await?.0, StreamEvent::ReturnRefused { .. }) {}
        tx.send(command(&seal, 9, nav(&format!("{origin}/admin")))).await?;
        while !matches!(event(&seal,&mut rx).await?.0, StreamEvent::Page{origin:ref o,..} if o==&origin) {}
        tx.send(command(&seal, 10, StreamInput::Return)).await?;
        assert!(timeout(Duration::from_secs(4), task).await???);
        assert!(tab.preview().await.is_err());
        tab.secrets.lock().unwrap().push("synthetic-echo".into());
        tab.shared.cdp.eval("document.querySelector('input').value='synthetic-echo'").await?;
        assert!(tab.checked_capture(72, Purpose::Sealed).await.is_err());
        tab.shared.cdp.eval("document.querySelector('input').value='query'").await?;
        let (mut frames, _) = tab.subscribe().await.unwrap();
        timeout(Duration::from_secs(4), frames.wait_for(Option::is_some)).await??;
        tab.shared.cdp.eval("document.querySelector('iframe').contentDocument.body.innerHTML='<input autocomplete=one-time-code value=123456>'").await?;
        timeout(Duration::from_secs(4), frames.wait_for(Option::is_none)).await??;
        tab.discard().await;
    }
    Ok(())
}

async fn popup_event(
    seal: &SalsaBox,
    rx: &mut mpsc::Receiver<Vec<u8>>,
    expected: &str,
) -> Result<Option<Uuid>> {
    loop {
        let (message, body) = event(seal, rx).await?;
        if let StreamEvent::Popup { id, origin, .. } = message {
            assert!(body.is_empty());
            assert_eq!(origin, expected);
            return Ok(id);
        }
    }
}
