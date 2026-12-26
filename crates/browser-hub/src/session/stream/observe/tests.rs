use super::*;
use tokio::time::timeout;

fn command(seal: &SalsaBox, seq: u64, input: StreamInput) -> Vec<u8> {
    let nonce = SalsaBox::generate_nonce(&mut OsRng);
    let body = serde_json::to_vec(&StreamCommand { seq, input, origin: String::new() }).unwrap();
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
    tx.send(command(&seal, 3, StreamInput::Return)).await?;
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
