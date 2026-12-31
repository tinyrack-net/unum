// Only the post-activation byte stream crosses the test process boundary.
// Base64 lines separate arbitrary mux bytes from libtest output on Windows.
mod flutter_attachment {
    use super::*;
    use crate::connect::transport::{session_client, session_listener};
    use anyhow::{Result, ensure};
    use tokio::io::{AsyncBufReadExt, BufReader};

    #[tokio::test]
    #[ignore = "driven by app/test/connect_rust_attachment_test.dart over pipes"]
    async fn authenticated_mux() -> Result<()> {
        timeout(Duration::from_secs(25), bridge()).await?
    }

    async fn bridge() -> Result<()> {
        let f = Fixture::new().await?;
        f.register(false).await?;
        let url = session_listener(f.root.clone(), &f.identity).await?;
        let io = session_client(&url, &f.leaf).await?;
        let mut tls = TlsConnector::from(f.client.clone()).connect("connect.invalid".try_into()?, io).await?;
        tls.write_all(&f.frame.0).await?;
        tls.flush().await?;
        let mut ack = [0; 4];
        tls.read_exact(&mut ack).await?;
        ensure!(&ack == b"UCO1", "activation failed");

        let mut lines = BufReader::new(tokio::io::stdin()).lines();
        let mut buf = [0; 8192];
        let mut exchanged = false;
        loop {
            tokio::select! {
                line = lines.next_line() => {
                    let Some(line) = line? else { break };
                    let bytes = URL_SAFE_NO_PAD.decode(line)?;
                    ensure!(bytes.len() <= 65536 + 9);
                    tls.write_all(&bytes).await?;
                    tls.flush().await?;
                }
                n = tls.read(&mut buf) => {
                    let n = n?;
                    ensure!(n > 0, "early session close");
                    println!("MUX:{}", URL_SAFE_NO_PAD.encode(&buf[..n]));
                    exchanged = true;
                }
            }
        }
        ensure!(exchanged, "missing Flutter exchange");
        tls.shutdown().await?;
        Ok(())
    }
}
