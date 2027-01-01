//! Environment snapshots: apply backpressure at each fixed-size object-store part.
use super::{Attachment, AttachmentMetadata, Attachments, Objects, clean_name, signature, text_mime};
use anyhow::{Context, Result, ensure};
use axum::body::Body;
use futures::TryStreamExt;
use object_store::MultipartUpload;
use tokio::sync::oneshot;
use uuid::Uuid;

// S3-compatible stores accept up to 10,000 parts; only the last may be short.
const PART: usize = 8 * 1024 * 1024;
pub(crate) const MAX_STREAM_BYTES: u64 = 10_000 * PART as u64;

impl Attachments {
    pub(crate) async fn stage_stream(&self, name: &str, body: Body) -> Result<Attachment> {
        let files = self.scoped(self.db.owner);
        let name = clean_name(name);
        let (mut cancel, _guard) = oneshot::channel();
        // Keep ownership through cancellation. Stop reading on disconnect, but
        // let an in-flight write finish before aborting. Once complete starts,
        // finish recording the pending row so the normal sweep can reclaim it.
        tokio::spawn(async move {
            let id = Uuid::new_v4();
            let path = Objects::new(files.db.owner, id, false).original;
            let mut upload = files.store.put_multipart(&path).await?;
            let result = async {
                let file = write_parts(id, name, body, &mut *upload, &mut cancel).await?;
                upload.complete().await.context("could not complete file upload")?;
                Ok::<_, anyhow::Error>(file)
            }
            .await;
            let file = match result {
                Ok(file) => file,
                Err(error) => {
                    if let Err(error) = upload.abort().await {
                        tracing::warn!(%error, %id, "could not abort file upload");
                    }
                    return Err(error);
                }
            };
            files.record_file("assistant", None, file, path).await
        })
        .await
        .context("file upload stopped")?
    }
}

async fn write_parts(
    id: Uuid,
    name: String,
    body: Body,
    upload: &mut dyn MultipartUpload,
    cancel: &mut oneshot::Sender<()>,
) -> Result<Attachment> {
    let mut input = body.into_data_stream();
    let mut part = Vec::with_capacity(PART);
    let mut size = 0;
    let mut info = Inspection::default();
    loop {
        let chunk = tokio::select! {
            biased;
            _ = cancel.closed() => anyhow::bail!("file upload cancelled"),
            chunk = input.try_next() => chunk.context("could not read file stream")?,
        };
        let Some(chunk) = chunk else { break };
        if chunk.len() as u64 > MAX_STREAM_BYTES - size {
            return Err(unum_proto::runtime::RuntimeFault {
                code: "FILE_TRANSFER_LIMIT".into(),
                actual: Some(size.saturating_add(chunk.len() as u64)),
                limit: Some(MAX_STREAM_BYTES),
                unit: Some("bytes".into()),
            }
            .into());
        }
        size += chunk.len() as u64;
        let mut bytes = &chunk[..];
        while !bytes.is_empty() {
            let n = bytes.len().min(PART - part.len());
            part.extend_from_slice(&bytes[..n]);
            bytes = &bytes[n..];
            if part.len() == PART {
                ensure!(!cancel.is_closed(), "file upload cancelled");
                info.push(&part)?;
                upload.put_part(std::mem::take(&mut part).into()).await?;
                part.reserve(PART);
            }
        }
    }
    if !part.is_empty() || size == 0 {
        info.push(&part)?;
        upload.put_part(part.into()).await?;
    }
    ensure!(!cancel.is_closed(), "file upload cancelled");
    let mime = info.mime.unwrap_or_else(|| {
        if info.binary || !info.tail.is_empty() { "application/octet-stream" } else { text_mime(&name) }
    });
    Ok(Attachment { id, name, mime: mime.into(), size, metadata: info.metadata })
}

// Sniff signatures and dimensions from the first part. Classify text only
// after checking the entire stream, not just a plausible-looking prefix.
#[derive(Default)]
struct Inspection {
    started: bool,
    mime: Option<&'static str>,
    metadata: AttachmentMetadata,
    binary: bool,
    // At most one incomplete UTF-8 code point at a part boundary.
    tail: Vec<u8>,
}

impl Inspection {
    fn push(&mut self, data: &[u8]) -> Result<()> {
        if !self.started {
            self.started = true;
            self.mime = signature(data);
            if let Some(mime) = self.mime {
                self.metadata = Attachments::snapshot_metadata(mime, data)?;
            }
        }
        if self.mime.is_none() && !self.binary {
            self.check_text(data);
        }
        Ok(())
    }

    fn check_text(&mut self, mut data: &[u8]) {
        if data.contains(&0) {
            self.binary = true;
            return;
        }
        while !self.tail.is_empty() {
            let Some((&byte, rest)) = data.split_first() else { return };
            self.tail.push(byte);
            data = rest;
            match std::str::from_utf8(&self.tail) {
                Ok(_) => self.tail.clear(),
                Err(e) if e.error_len().is_none() => continue,
                Err(_) => {
                    self.binary = true;
                    return;
                }
            }
        }
        if let Err(e) = std::str::from_utf8(data) {
            self.binary = e.error_len().is_some();
            if !self.binary {
                self.tail.extend_from_slice(&data[e.valid_up_to()..]);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{attachments::MAX_FILE_BYTES, db::Db};
    use axum::body::Bytes;
    use futures::stream;
    use object_store::local::LocalFileSystem;
    use std::{io, sync::Arc};

    async fn setup(dir: &tempfile::TempDir) -> Result<Attachments> {
        Ok(Attachments::new(
            Db::connect(&unum_test_db::fresh().await?).await?,
            Arc::new(LocalFileSystem::new_with_prefix(dir.path())?),
        ))
    }

    #[tokio::test]
    async fn large_snapshot_is_downloadable_but_not_inline() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let files = setup(&dir).await?;
        let chats = crate::chat::Conversations::load(files.db.clone()).await?;
        let chat = chats.create("Current", None).await?.id;
        let block = Bytes::from(vec![b'a'; PART]);
        let chunks = std::iter::once(block.slice(1..))
            .chain([Bytes::from_static("한".as_bytes())])
            .chain(std::iter::repeat_n(block, MAX_FILE_BYTES / PART - 1));
        let body = Body::from_stream(stream::iter(chunks.map(Ok::<_, io::Error>)));
        let file = files.stage_stream("../large.md", body).await?;
        assert_eq!(file.name, "large.md");
        assert_eq!(file.mime, "text/markdown");
        assert_eq!(file.size, MAX_FILE_BYTES as u64 + 2);
        assert!(files.accessible(file.id).await.is_err());
        assert!(files.scoped(Uuid::new_v4()).key(file.id).await.is_err());
        Attachments::publish(&mut *files.db.pool.acquire().await?, files.db.owner, chat, file.id).await?;
        assert_eq!(files.accessible(file.id).await?, file);
        assert!(files.bytes(file.id).await.unwrap_err().to_string().contains("too large"));
        assert!(files.read_text(chat, file.id, 0).await.is_err());
        let path = files.key(file.id).await?;
        let boundary = files.store.get_range(&path, PART as u64 - 1..PART as u64 + 2).await?;
        assert_eq!(&boundary[..], "한".as_bytes());
        assert!(!files.discard(file.id).await?);
        files.remove(file.id).await?;
        assert!(files.key(file.id).await.is_err());
        assert!(files.store.head(&path).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn cancellation_after_first_part_never_publishes() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let files = setup(&dir).await?;
        let (ready, wait) = oneshot::channel();
        let body = Body::from_stream(futures::StreamExt::chain(
            stream::once(async { Ok::<_, io::Error>(vec![42u8; PART]) }),
            stream::once(async move {
                let _ = ready.send(());
                std::future::pending::<io::Result<Vec<u8>>>().await
            }),
        ));
        let job = tokio::spawn(async move { files.stage_stream("partial.bin", body).await });
        tokio::time::timeout(std::time::Duration::from_secs(8), wait).await??;
        job.abort();
        assert!(job.await.unwrap_err().is_cancelled());
        let store = LocalFileSystem::new_with_prefix(dir.path())?;
        use object_store::ObjectStore;
        tokio::time::timeout(std::time::Duration::from_secs(8), async {
            loop {
                if store.list(None).try_next().await.unwrap().is_none() {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        })
        .await?;
        Ok(())
    }
    #[tokio::test]
    async fn failed_body_and_failed_row_leave_no_new_objects() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let files = setup(&dir).await?;
        let earlier = files.stage_stream("old", Body::from("old")).await?;
        let chunks = [Ok(vec![0; PART]), Err(io::Error::other("broken body"))];
        assert!(files.stage_stream("broken", Body::from_stream(stream::iter(chunks))).await.is_err());
        sqlx::query(
            "CREATE TRIGGER reject_insert BEFORE INSERT ON attachments
             FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('failed')",
        )
        .execute(&files.db.pool)
        .await?;
        assert!(files.stage_stream("old", Body::from("new")).await.is_err());
        assert_eq!(files.bytes(earlier.id).await?, b"old");
        let path = files.key(earlier.id).await?;
        let parent = dir.path().join(path.as_ref()).parent().unwrap().to_owned();
        assert_eq!(std::fs::read_dir(parent)?.count(), 1);
        sqlx::query("UPDATE attachments SET created_at=0").execute(&files.db.pool).await?;
        assert_eq!(files.expire().await?, 1);
        assert!(files.store.head(&path).await.is_err());
        Ok(())
    }
}
