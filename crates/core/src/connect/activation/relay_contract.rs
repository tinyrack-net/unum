mod relay_contract {
    use super::*;
    use crate::connect::transport;
    use anyhow::{Context, Result, ensure};
    use serde_json::Value;
    use tokio::io::{AsyncBufReadExt, BufReader};
    use tokio_tungstenite::tungstenite::{Error, client::IntoClientRequest};
    use unum_proto::connect::stream::{Decoder, Frame as Packet, Kind};

    #[tokio::test]
    #[ignore = "requires Python, Node and sibling unum-connect with local Miniflare"]
    async fn miniflare_relay_session() -> Result<()> {
        use std::process::Stdio;
        let mut mock = tokio::process::Command::new("python")
            .current_dir(concat!(env!("CARGO_MANIFEST_DIR"), "/../../scripts"))
            .args(["-B", "mock_llm.py", "--port", "0"])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn()?;
        let mut ready = BufReader::new(mock.stdout.take().unwrap()).lines();
        let model_port: u16 =
            timeout(Duration::from_secs(5), ready.next_line()).await??.context("mock not ready")?.parse()?;
        let mut child = tokio::process::Command::new("node")
            .current_dir(concat!(env!("CARGO_MANIFEST_DIR"), "/../../../unum-connect"))
            .arg("tests/rust-relay-contract.mjs")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .spawn()?;
        let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
        let result = timeout(Duration::from_secs(35), async {
            let port = lines.next_line().await?.context("Miniflare not ready")?.parse()?;
            exercise(port, model_port).await
        })
        .await;
        let mut input = child.stdin.take().unwrap();
        if matches!(result, Ok(Ok(()))) {
            input.write_all(b"verify").await?;
        }
        drop(input);
        let status = timeout(Duration::from_secs(6), child.wait()).await??;
        result??;
        ensure!(status.success(), "Miniflare relay or storage verification failed");
        eprintln!("A10: relay both directions, live + final D1, live DO storage clean; outbound=0");
        Ok(())
    }
    async fn create(request: reqwest::RequestBuilder) -> Result<Value> {
        let r = request.send().await?;
        ensure!(r.status() == 201, "registration or issuance rejected");
        Ok(r.json().await?)
    }
    async fn exercise(port: u16, model_port: u16) -> Result<()> {
        let mut f = Fixture::new().await?;
        let mut config = crate::store::Connections::default();
        let provider = Uuid::new_v4();
        config.providers.push(serde_json::from_value(serde_json::json!({
            "id":provider,"name":"A10 local", "bearer":false,"header_names":[],
            "model_overrides":{},"model_efforts":{},
            "config":{"kind":"custom","base_url":format!("http://127.0.0.1:{model_port}/local/v1"),
                "protocol":"chat","auth":"none","auth_header":"","header_templates":{},"extra_body":{}}
        }))?);
        config.default_model =
            Some(unum_proto::client::DefaultModel { provider, model: "a10-model-7f26".into() });
        f.owner.set_llm(&config).await?;
        let client = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .retry(reqwest::retry::never())
            .build()?;
        let base = format!("http://127.0.0.1:{port}/v1");
        let registration = create(client.post(format!("{base}/servers"))).await?;
        let server: Uuid = registration["serverId"].as_str().context("server id")?.parse()?;
        let admin = registration["managementBearer"].as_str().context("management bearer")?;
        f.identity.server_id = server;
        f.frame.0[4..20].copy_from_slice(server.as_bytes());
        f.identity.loopback_relay_transport(port, admin)?;
        f.identity.relay_url = Some("https://relay.invalid".into());
        f.identity.protection =
            Some(crate::store::connect::delivery::DeliveryProtector::new(&[31; 32])?.into());
        f.register(true).await?;
        let devices = format!("{base}/servers/{server}/devices");
        let registered = create(client.post(&devices).bearer_auth(admin)).await?;
        let device: Uuid = registered["deviceId"].as_str().context("device id")?.parse()?;
        let grant = format!("{devices}/{device}/grants/relay");
        ensure!(client.put(&grant).bearer_auth(admin).send().await?.status() == 204);
        let fp = URL_SAFE_NO_PAD.encode(Sha256::digest(f.leaf.as_ref()));
        ensure!(f.owner.save_connect_remote(f.id, &fp, server, device).await?);
        let refresh = registered["refreshBearer"].as_str().context("refresh bearer")?;
        let issued =
            create(client.post(format!("{base}/refresh/{server}/{device}/relay")).bearer_auth(refresh))
                .await?;
        let bearer = issued["bearer"].as_str().context("device credential")?;
        let target = BoundRelay { owner: f.owner.db.owner, session: f.id, device };
        let host = async {
            let socket = f
                .identity
                .relay_session_once(&f.owner, f.id, device, Duration::from_secs(10))
                .await
                .context("server rendezvous")?;
            transport::outbound_session(socket, &f.identity, f.root.clone(), target).await;
            Ok::<_, anyhow::Error>(())
        };
        let phone = async {
            let url = format!("ws://127.0.0.1:{port}/v1/relay/{server}/{device}/device");
            let ws = loop {
                let mut request = url.as_str().into_client_request()?;
                let mut auth = reqwest::header::HeaderValue::from_str(&format!("Bearer {bearer}"))?;
                auth.set_sensitive(true);
                request.headers_mut().insert("authorization", auth);
                match tokio_tungstenite::connect_async(request).await {
                    Ok((ws, _)) => break ws,
                    // Only retry an explicit server-not-yet-waiting response.
                    Err(Error::Http(r)) if r.status() == 409 => {
                        tokio::time::sleep(Duration::from_millis(30)).await
                    }
                    _ => anyhow::bail!("device upgrade rejected"),
                }
            };
            let (io, closed) = transport::relay_device_io(ws, &f.leaf).await?;
            let mut tls =
                TlsConnector::from(f.client.clone()).connect("connect.invalid".try_into()?, io).await?;
            tls.write_all(&f.frame.0).await?;
            tls.flush().await?;
            let mut ack = [0; 4];
            tls.read_exact(&mut ack).await?;
            ensure!(&ack == b"UCO1");
            ensure!(!f.owner.connect_device(f.id, &fp).await?.unwrap().push);
            ensure!(native_grant(&mut tls, b"enable").await?.as_slice() == b"unavailable");
            ensure!(!f.owner.connect_device(f.id, &fp).await?.unwrap().push);
            ensure!(native_grant(&mut tls, b"disable").await?.as_slice() == b"disabled");
            ensure!(f.owner.connect_remote_active(server, f.id, device).await?);
            eprintln!("Legacy push enrollment rejected; original relay preserved");
            exchange(&mut tls, target.owner).await?;
            ensure!(client.delete(&grant).bearer_auth(admin).send().await?.status() == 204);
            // Withdrawal closes the outer WebSocket rather than sending TLS close_notify.
            ensure!(tls.get_mut().0.read(&mut [0; 1]).await? == 0);
            ensure!(closed.await? == 1008, "missing policy close");
            Ok::<_, anyhow::Error>(())
        };
        tokio::try_join!(host, phone)?;
        Ok(())
    }
    async fn native_grant(
        io: &mut (impl AsyncRead + AsyncWrite + Unpin),
        command: &[u8],
    ) -> Result<zeroize::Zeroizing<Vec<u8>>> {
        use unum_proto::connect::stream::PUSH_ID;
        let request = Packet { kind: Kind::PushRequest, id: PUSH_ID, payload: command.to_vec() };
        io.write_all(&request.encode()?).await?;
        io.flush().await?;
        ensure!(io.read_u8().await? == Kind::PushReply as u8);
        ensure!(io.read_u32().await? == PUSH_ID);
        let length = io.read_u32().await? as usize;
        ensure!(matches!(length, 6 | 8 | 11));
        let mut data = zeroize::Zeroizing::new(vec![0; length]);
        io.read_exact(&mut data).await?;
        Ok(data)
    }
    async fn exchange(io: &mut (impl AsyncRead + AsyncWrite + Unpin), owner: Uuid) -> Result<()> {
        for (id, meta) in [(1, r#"{"path":"/api/me"}"#), (2, r#"{"socket":"/ws"}"#)] {
            io.write_all(&Packet { kind: Kind::Open, id, payload: meta.as_bytes().to_vec() }.encode()?)
                .await?;
        }
        io.flush().await?;
        let mut decoder = Decoder::default();
        let mut body = Vec::new();
        let (mut reading, mut chat, mut account, mut pong) = (false, false, false, false);
        let mut buf = [0; 2048];
        while !(account && pong) {
            let n = io.read(&mut buf).await?;
            ensure!(n > 0, "early relay close");
            for packet in decoder.feed(&buf[..n])? {
                let json = || serde_json::from_slice::<Value>(&packet.payload);
                match (packet.id, packet.kind) {
                    (1, Kind::Response) if !reading => {
                        ensure!(json()?["status"] == 200);
                        reading = true;
                    }
                    (1, Kind::Data) if reading && !account => {
                        ensure!(body.len() + packet.payload.len() <= 8192);
                        body.extend(packet.payload);
                    }
                    (1, Kind::Finish) if reading && !account => {
                        let me: Value = serde_json::from_slice(&body)?;
                        ensure!(me["id"] == owner.to_string() && me.get("token").is_none());
                        account = true;
                    }
                    (2, Kind::Response) if !chat => {
                        ensure!(json()?["status"] == 101);
                        chat = true;
                        let ping =
                            Packet { kind: Kind::Text, id: 2, payload: br#"{"type":"ping"}"#.to_vec() };
                        io.write_all(&ping.encode()?).await?;
                        io.flush().await?;
                    }
                    (2, Kind::Text) if chat => pong |= json()?["type"] == "pong",
                    _ => anyhow::bail!("unexpected relay packet"),
                }
            }
        }
        attachments(io, &mut decoder).await?;
        eprintln!("Relay attachment: upload 88200, range 80000, discard 204, subsequent lookup 404");
        decoder.finish()?;
        Ok(())
    }
    // Cross the actual Miniflare relay in both directions, not just a local mux.
    async fn attachments(
        io: &mut (impl AsyncRead + AsyncWrite + Unpin),
        decoder: &mut Decoder,
    ) -> Result<()> {
        let data = b"a10-file-7f26-opaque\n".repeat(4200);
        assert_eq!(data.len(), 88200);
        let mut file = Uuid::nil();
        let (png, _, _, _) = crate::attachments::encode_image(image::DynamicImage::new_rgba8(17, 9))?;
        for id in 3..=7 {
            let data = if id == 7 { &png } else { &data };
            let path = format!("/api/attachments/{file}");
            let (meta, expected) = match id {
                3 => (serde_json::json!({"upload":"첨부.txt","length":data.len()}), 200),
                4 => (serde_json::json!({"path":path,"range":"bytes=100-80099"}), 206),
                7 => (serde_json::json!({"upload":"a10-eye-7f26.png","length":data.len()}), 200),
                5 => (serde_json::json!({"discard":file}), 204),
                _ => (serde_json::json!({"path":path}), 404),
            };
            let open = Packet { kind: Kind::Open, id, payload: serde_json::to_vec(&meta)? };
            io.write_all(&open.encode()?).await?;
            io.flush().await?;
            let mut chunks = data.chunks(65536);
            let mut body = Vec::new();
            let (mut sent, mut response, mut done) = (false, false, false);
            let mut buf = [0; 8192];
            while !done {
                let n = io.read(&mut buf).await?;
                ensure!(n > 0, "early close during attachment exchange");
                for p in decoder.feed(&buf[..n])? {
                    if p.id == 2 && p.kind == Kind::Text {
                        continue;
                    }
                    ensure!(p.id == id && !done);
                    match p.kind {
                        Kind::Binary if matches!(id, 3 | 7) && !sent && !response && p.payload.is_empty() => {
                            let (kind, payload) = match chunks.next() {
                                Some(chunk) => (Kind::Data, chunk.to_vec()),
                                None => {
                                    sent = true;
                                    (Kind::Finish, Vec::new())
                                }
                            };
                            io.write_all(&Packet { kind, id, payload }.encode()?).await?;
                            io.flush().await?;
                        }
                        Kind::Response if !response && (!matches!(id, 3 | 7) || sent) => {
                            let status = &serde_json::from_slice::<Value>(&p.payload)?["status"];
                            ensure!(status == expected, "attachment channel {id} status {status}");
                            response = true;
                        }
                        Kind::Data if response => {
                            ensure!(body.len() + p.payload.len() <= data.len().max(8192));
                            body.extend(p.payload);
                        }
                        Kind::Finish if response => done = true,
                        _ => anyhow::bail!("unexpected attachment frame on {id}"),
                    }
                }
            }
            match id {
                3 => {
                    let item: Value = serde_json::from_slice(&body)?;
                    ensure!(item["name"] == "첨부.txt" && item["size"] == data.len());
                    file = serde_json::from_value(item["id"].clone())?;
                }
                4 => ensure!(body == data[100..80100]),
                7 => {
                    let item: Value = serde_json::from_slice(&body)?;
                    ensure!(item["mime"] == "image/png" && item["size"] == png.len());
                    vision_turn(io, decoder, serde_json::from_value(item["id"].clone())?).await?;
                }
                5 => ensure!(body.is_empty()),
                _ => {}
            }
        }
        Ok(())
    }
    async fn vision_turn(
        io: &mut (impl AsyncRead + AsyncWrite + Unpin),
        decoder: &mut Decoder,
        file: Uuid,
    ) -> Result<()> {
        let mut reply = String::new();
        let mut sent = false;
        let mut buf = [0; 8192];
        let open = Packet { kind: Kind::Text, id: 2, payload: br#"{"type":"open"}"#.to_vec() };
        io.write_all(&open.encode()?).await?;
        io.flush().await?;
        loop {
            let n = io.read(&mut buf).await?;
            ensure!(n > 0, "early close during vision turn");
            for p in decoder.feed(&buf[..n])? {
                ensure!(p.id == 2 && p.kind == Kind::Text);
                let event: Value = serde_json::from_slice(&p.payload)?;
                match event["type"].as_str() {
                    Some("opened") if !sent => {
                        let payload = serde_json::to_vec(&serde_json::json!({"type":"user_message",
                            "text":"a10-chat-7f26 @say a10-reply:{{images}}", "attachments":[file]}))?;
                        io.write_all(&Packet { kind: Kind::Text, id: 2, payload }.encode()?).await?;
                        io.flush().await?;
                        sent = true;
                    }
                    Some("assistant_delta") => reply.push_str(event["text"].as_str().context("delta")?),
                    Some("turn_done") => {
                        ensure!(sent && reply == "a10-reply:1", "missing mock vision acknowledgement");
                        eprintln!("A10: mock vision response matched, images=1");
                        return Ok(());
                    }
                    Some("error") => anyhow::bail!("vision turn rejected"),
                    _ => {}
                }
            }
        }
    }
}
