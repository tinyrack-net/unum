//! Exercise the actual HTTP clients with a local chunked response and virtual time.
use super::*;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    time,
};
use unum_proto::vault::{PutSecret, SecretKind};

enum Scenario {
    Idle,
    Heartbeats,
    Discovery,
}

async fn exercise(authenticated: bool, scenario: Scenario) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let dir = tempfile::tempdir().unwrap();
    let (vault, _) = Vault::open(dir.path().into(), None, None).await.unwrap();
    let transport = if authenticated {
        let key = vault
            .proxy_client()
            .create_connection_draft(
                &PutSecret {
                    origins: vec![origin.clone()],
                    kind: SecretKind::ApiToken,
                    name: "test".into(),

                    fields: [("token".into(), "x".into())].into(),
                },
                &origin,
            )
            .await
            .unwrap();
        let config = crate::store::Config::Preset { preset: "bifrost".into(), base_url: Some(origin) };
        let provider = Provider {
            id: uuid::Uuid::new_v4(),
            name: "mock".into(),
            config,
            model_overrides: Default::default(),
            model_input_overrides: Default::default(),
            model_output_overrides: Default::default(),
            model_efforts: Default::default(),
            credential: Some(key),
            bearer: true,
            header_names: vec![],
            codex_version: None,
            binding_key: None,
        };
        Transport::provider(&provider, provider.endpoint(), &vault, uuid::Uuid::new_v4(), "mock".into())
    } else {
        Transport::bifrost(origin, None)
    };
    let upstream = async {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        while !request.windows(4).any(|s| s == b"\r\n\r\n") {
            assert_ne!(socket.read_buf(&mut request).await.unwrap(), 0);
        }
        assert_eq!(String::from_utf8(request).unwrap().contains("Bearer x"), authenticated);
        socket
            .write_all(
                b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n",
            )
            .await
            .unwrap();
        socket
    };
    let request = async {
        match scenario {
            Scenario::Discovery => transport.send(transport.get("models")).await,
            _ => transport.send_stream(transport.post("chat/completions")).await,
        }
    };
    let (mut socket, response) =
        time::timeout(Duration::from_secs(10), async { tokio::join!(upstream, request) }).await.unwrap();
    let mut response = response.unwrap();
    // Pause only while advancing a pending read; real socket I/O must not auto-advance time.
    let (chunks, remaining) = match scenario {
        Scenario::Idle => (4, 300),
        Scenario::Heartbeats => (20, 300), // 4000s, well beyond the old 30 minute cap
        Scenario::Discovery => (0, if authenticated { 120 } else { 300 }),
    };
    // The short local preset key also occurs in unrelated SSE payloads.
    let payload = if matches!(scenario, Scenario::Heartbeats) { ": alive\n\n" } else { "data: x\n\n" };
    let frame = format!("{:x}\r\n{payload}\r\n", payload.len());
    for _ in 0..chunks {
        let mut read = std::pin::pin!(response.chunk());
        assert!(futures::poll!(&mut read).is_pending());
        time::pause();
        time::advance(Duration::from_secs(200)).await;
        time::resume();
        socket.write_all(frame.as_bytes()).await.unwrap();
        assert_eq!(read.await.unwrap().unwrap().as_ref(), payload.as_bytes());
    }
    if matches!(scenario, Scenario::Heartbeats) {
        socket.write_all(b"9\r\ndata: x\n\n\r\n0\r\n\r\n").await.unwrap();
        assert_eq!(response.text().await.unwrap(), "data: x\n\n");
        return;
    }
    let mut read = std::pin::pin!(response.chunk());
    assert!(futures::poll!(&mut read).is_pending());
    time::pause();
    time::advance(Duration::from_secs(remaining - 2)).await;
    assert!(futures::poll!(&mut read).is_pending());
    time::advance(Duration::from_secs(3)).await;
    let std::task::Poll::Ready(Err(error)) = futures::poll!(&mut read) else { panic!("missing timeout") };
    assert!(error.is_timeout());
    time::resume();
}

#[tokio::test]
async fn vault_stream_survives_progress_but_not_silence() {
    exercise(true, Scenario::Idle).await;
}

#[tokio::test]
async fn direct_stream_survives_progress_but_not_silence() {
    exercise(false, Scenario::Idle).await;
}

#[tokio::test]
async fn long_running_stream_can_finish_after_an_hour_of_heartbeats() {
    exercise(true, Scenario::Heartbeats).await;
    exercise(false, Scenario::Heartbeats).await;
}

#[tokio::test]
async fn discovery_keeps_its_original_limits() {
    exercise(true, Scenario::Discovery).await;
    exercise(false, Scenario::Discovery).await;
}
