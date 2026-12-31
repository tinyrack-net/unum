// Test-only loopback carrier. The public Android leaf pin comes from the
// dedicated instrumentation over stdin, never from the connecting socket.
mod android_peer {
    use super::*;
    use anyhow::{Result, ensure};
    use rustls::pki_types::CertificateDer;
    use std::io::Write;
    use tokio::net::{TcpListener, TcpStream};

    async fn accept(
        socket: &TcpListener,
        identity: &ServerIdentity,
        fingerprint: &str,
    ) -> Result<(TlsStream<TcpStream>, VerifiedPeer)> {
        let (mut io, addr) = socket.accept().await?;
        ensure!(addr.ip().is_loopback());
        let len = io.read_u16().await? as usize;
        ensure!((1..=8192).contains(&len));
        let mut der = vec![0; len];
        io.read_exact(&mut der).await?;
        ensure!(URL_SAFE_NO_PAD.encode(Sha256::digest(&der)) == fingerprint);
        let leaf = CertificateDer::from(der);
        let config = identity.pairing_config(leaf.clone())?;
        let tls = TlsAcceptor::from(config).accept(io).await?;
        let proof = peer::verify_completed(tls.get_ref().1, &leaf)?;
        ensure!(proof.fingerprint() == fingerprint);
        Ok((tls, proof))
    }

    #[tokio::test]
    #[ignore = "requires the dedicated Android run_rust.py driver"]
    async fn android_mtls_me() -> Result<()> {
        timeout(Duration::from_secs(65), exchange()).await?
    }

    async fn exchange() -> Result<()> {
        use tokio::io::{AsyncBufReadExt, BufReader};
        let mut f = Fixture::new().await?;
        f.identity.direct_url = Some("https://probe.invalid".into());
        let socket = TcpListener::bind("127.0.0.1:0").await?;
        println!(
            "ANDROID {} {} {}",
            socket.local_addr()?.port(),
            f.identity.server_id,
            f.identity.fingerprint
        );
        std::io::stdout().flush()?;
        let mut lines = BufReader::new(tokio::io::stdin()).lines();
        let pin = lines.next_line().await?.ok_or_else(|| anyhow::anyhow!("missing device pin"))?;
        ensure!(pin.len() == 43 && URL_SAFE_NO_PAD.decode(&pin)?.len() == 32);
        // Instead of a QR, send the one-time invite inside a separate pinned
        // mTLS channel. No credentials pass through stdout, APK or adb args.
        let (mut control, _) = accept(&socket, &f.identity, &pin).await?;
        let invite = f
            .owner
            .issue_connect_invite(f.id, crate::store::now() + 60, false, false)
            .await?
            .ok_or_else(|| anyhow::anyhow!("invite refused"))?;
        ensure!(invite.secret.len() == 43);
        control.write_all(invite.id.as_bytes()).await?;
        control.write_all(invite.secret.as_bytes()).await?;
        control.flush().await?;
        let (tls, proof) = accept(&socket, &f.identity, &pin).await?;
        let approval = async {
            loop {
                let claim = f
                    .owner
                    .connect_invite(f.id, invite.id)
                    .await?
                    .ok_or_else(|| anyhow::anyhow!("missing claim"))?;
                if let Some(fp) = claim.fingerprint {
                    ensure!(fp == pin && !claim.approved && !claim.remote && !claim.push);
                    ensure!(claim.name.as_deref() == Some("AndroidProbe"));
                    ensure!(f.owner.approve_connect_invite(f.id, invite.id, &pin).await?);
                    break;
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
            Ok::<_, anyhow::Error>(())
        };
        let pair = crate::connect::pair::serve(
            tls,
            &f.root.store,
            proof.fingerprint(),
            &f.identity,
            Some(invite.id),
        );
        tokio::try_join!(pair, approval)?;
        ensure!(f.owner.connect_invite(f.id, invite.id).await?.is_none());
        let devices = f.owner.connect_devices(f.id).await?;
        ensure!(
            devices.len() == 1 && devices[0].fingerprint == pin && !devices[0].push && !devices[0].remote
        );
        let (tls, verified) = accept(&socket, &f.identity, &pin).await?;
        // The client reports the exact /api/me account and session on the
        // independent encrypted control stream before closing the session.
        let completed = async {
            let mut ids = [0; 32];
            control.read_exact(&mut ids).await?;
            ensure!(&ids[..16] == f.owner.db.owner.as_bytes() && &ids[16..] == devices[0].session.as_bytes());
            // Match the API's live UserScope: Store::scoped alone has the root watch sender.
            let scope = f.root.for_owner(f.owner.db.owner);
            ensure!(scope.store.revoke_connect_device(f.id, devices[0].session).await?);
            ensure!(f.owner.connect_devices(f.id).await?.is_empty());
            Ok::<_, anyhow::Error>(())
        };
        tokio::try_join!(serve(tls, verified, &f.identity, &f.root, None), completed)?;
        control.write_all(b"OK").await?;
        control.flush().await?;
        println!("ANDROID approved activated owner-verified revoked");
        Ok(())
    }
}
