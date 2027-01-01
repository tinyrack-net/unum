//! Text can also come from a draft in this conversation. Media must be published.
//! Store a reproducible selection, never provider payloads. A file_send result alone never creates a model content part.
mod audio;
mod excerpt;
mod pdf;

use crate::{
    agent::Turn,
    attachments::{self, Attachments},
    llm::{MediaPart, Message},
};
use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use uuid::Uuid;

// Reuse bounded derivatives between selection and subsequent provider requests.
// This is not a file source. Always recheck publication first, even on hits.
#[derive(Default)]
pub(crate) struct Cache(std::sync::Mutex<std::collections::VecDeque<(Uuid, Source, Vec<u8>)>>);
impl Cache {
    pub(crate) fn contains(&self, id: Uuid) -> bool {
        self.0.lock().unwrap().iter().any(|(file, _, _)| *file == id)
    }
    fn get(&self, id: Uuid, source: &Source) -> Option<Vec<u8>> {
        self.0
            .lock()
            .unwrap()
            .iter()
            .find(|(file, s, _)| *file == id && s == source)
            .map(|(_, _, data)| data.clone())
    }
    pub(crate) fn insert(&self, part: &MediaPart, data: Vec<u8>) {
        let mut queue = self.0.lock().unwrap();
        queue.retain(|(id, s, _)| *id != part.attachment || *s != part.source);
        queue.push_back((part.attachment, part.source.clone(), data));
        let mut size = queue.iter().map(|(_, _, b)| b.len()).sum::<usize>();
        while size > 32 * 1024 * 1024 || queue.len() > 64 {
            if let Some((_, _, b)) = queue.pop_front() {
                size -= b.len();
            } else {
                break;
            }
        }
    }
    pub(crate) fn remove(&self, id: Uuid) {
        self.0.lock().unwrap().retain(|(file, _, _)| *file != id);
    }
}

/// Previews seen by one agent run. Dropping it on completion, error or
/// cancellation releases them; history keeps only a reference to nothing.
pub(crate) struct Previews {
    cache: std::sync::Arc<Cache>,
    ids: Vec<Uuid>,
}
impl Previews {
    pub(crate) fn new(files: &Attachments) -> Self {
        Self { cache: files.previews.clone(), ids: Vec::new() }
    }
    pub(crate) fn track(&mut self, parts: &[MediaPart]) {
        self.ids.extend(parts.iter().map(|p| p.attachment));
    }
}
impl Drop for Previews {
    fn drop(&mut self) {
        for &id in &self.ids {
            self.cache.remove(id);
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Source {
    #[default]
    Attachment,
    Image(Image),
    Pdf {
        page: u32,
    },
    Audio {
        start_ms: u64,
        end_ms: Option<u64>,
        duration_ms: u64,
    },
}
impl Source {
    pub fn is_default(&self) -> bool {
        matches!(self, Self::Attachment)
    }
    pub fn audio(&self) -> bool {
        matches!(self, Self::Audio { .. })
    }
}
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Image {
    detail: Option<String>,
    region: Option<Region>,
}
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Region {
    x: u32,
    y: u32,
    width: u32,
    height: u32,
}
#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
struct Audio {
    start: Option<f64>,
    end: Option<f64>,
}
#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
struct Pdf {
    pages: Option<String>,
    format: Option<String>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Read {
    id: Uuid,
    offset: Option<usize>,
    text: Option<excerpt::Lines>,
    image: Option<Image>,
    audio: Option<Audio>,
    pdf: Option<Pdf>,
}

pub(crate) fn schema() -> Value {
    let positive = json!({"type":"integer","minimum":1});
    let coord = json!({"type":"integer","minimum":0});
    let seconds = json!({"type":"number","minimum":0});
    json!({"type":"object","required":["id"],"additionalProperties":false,"properties":{
        "id":{"type":"string"},"offset":{"type":"integer","minimum":0,"description":"Text character offset, instead of text line selection."},
        "text":excerpt::schema(),
        "image":{"type":"object","additionalProperties":false,"properties":{"detail":{"type":"string","enum":["auto","low","high","original"]},"region":{"type":"object","description":"Crop in oriented original pixels before resizing.","additionalProperties":false,"required":["x","y","width","height"],"properties":{"x":coord,"y":coord,"width":positive,"height":positive}}}},
        "audio":{"type":"object","description":"Seconds, up to 300 per excerpt. Requires audio input support.","additionalProperties":false,"properties":{"start":seconds,"end":seconds}},
        "pdf":{"type":"object","additionalProperties":false,"properties":{"pages":{"type":"string","description":"1-based e.g. 1,3-5. Up to eight pages; defaults to first eight."},"format":{"type":"string","enum":["auto","text","visual"]}}}
    }})
}

// Local resource ceilings, independent of the provider's per-request constraints.
const PREVIEW_EDGE: u32 = 512;
const AUTO_EDGE: u32 = 1536;
const ORIGINAL_EDGE: u32 = 4096;

fn image_input(bytes: &[u8], spec: &Image) -> Result<(Vec<u8>, &'static str, u32, u32)> {
    let mut img = attachments::decode_image(bytes)?;
    if let Some(r) = &spec.region {
        ensure!(
            r.width > 0
                && r.height > 0
                && r.x.checked_add(r.width).is_some_and(|n| n <= img.width())
                && r.y.checked_add(r.height).is_some_and(|n| n <= img.height()),
            "Region outside oriented image"
        );
        img = img.crop_imm(r.x, r.y, r.width, r.height);
    }
    let edge = match spec.detail.as_deref().unwrap_or("auto") {
        "low" => PREVIEW_EDGE,
        "auto" => AUTO_EDGE,
        "high" => attachments::MAX_IMAGE_EDGE,
        "original" => {
            ensure!(
                img.width().max(img.height()) <= ORIGINAL_EDGE,
                "Original too large; select a region up to {ORIGINAL_EDGE} pixels per edge"
            );
            ORIGINAL_EDGE
        }
        _ => bail!("Invalid image detail"),
    };
    if img.width().max(img.height()) > edge {
        img = img.resize(edge, edge, image::imageops::FilterType::Lanczos3);
    }
    let out = attachments::encode_image(img)?;
    ensure!(
        out.0.len() <= unum_proto::client::MAX_IMAGE_BYTES,
        "Image input too large; select a smaller region"
    );
    Ok(out)
}

pub(crate) async fn read(turn: &Turn<'_>, args: &Value, parts: &mut Vec<MediaPart>) -> Result<String> {
    select(&turn.server.attachments, serde_json::from_value(args.clone())?, turn.llm.accepts_audio(), parts)
        .await
}

async fn select(
    files: &Attachments,
    req: Read,
    audio_supported: bool,
    parts: &mut Vec<MediaPart>,
) -> Result<String> {
    let Read { id, offset, text, image, audio, pdf } = req;
    let file = files.accessible(id).await?;
    let mime = file.mime.as_str();
    let is_text = mime.starts_with("text/") || mime == "application/json";
    let is_audio = mime.starts_with("audio/")
        || (mime == "application/octet-stream"
            && file.name.rsplit_once('.').is_some_and(|(_, ext)| {
                matches!(ext.to_ascii_lowercase().as_str(), "wav" | "mp3" | "aac" | "flac" | "m4a")
            }));
    ensure!(
        (offset.is_none() || (is_text && text.is_none()))
            && (text.is_none() || is_text)
            && (image.is_none() || file.is_image())
            && (audio.is_none() || is_audio)
            && (pdf.is_none() || mime == "application/pdf"),
        "Options do not match file type"
    );
    if is_text {
        if let Some(range) = text {
            let bytes = files.bytes(id).await?;
            return tokio::task::spawn_blocking(move || excerpt::lines(bytes, range)).await?;
        }
        return files.text(file, offset.unwrap_or_default()).await;
    }
    files.published(id).await?;
    if file.is_image() {
        let spec = image.unwrap_or_default();
        let bytes = files.bytes(id).await?;
        let (spec, data, mime, width, height) = tokio::task::spawn_blocking(move || -> Result<_> {
            let (data, mime, w, h) = image_input(&bytes, &spec)?;
            Ok((spec, data, mime, w, h))
        })
        .await??;
        let part = MediaPart {
            attachment: id,
            mime: mime.into(),
            width,
            height,
            source: Source::Image(spec),
            data: None,
        };
        files.media_cache.insert(&part, data);
        parts.push(part);
        return Ok(
            json!({"id":id,"representation":"image","frame":1,"width":width,"height":height}).to_string()
        );
    }
    if mime == "application/pdf" {
        let options = pdf.unwrap_or_default();
        let bytes = files.bytes(id).await?;
        let output = tokio::task::spawn_blocking(move || {
            pdf::prepare(bytes, options.pages.as_deref(), options.format.as_deref().unwrap_or("auto"))
        })
        .await??;
        let visual = !output.images.is_empty();
        ensure!(
            visual || !output.text.is_empty(),
            "No text layer in selection; use visual mode with a vision model"
        );
        for (page, png) in output.pages.iter().zip(output.images) {
            let (width, height) = image::ImageReader::new(std::io::Cursor::new(&png))
                .with_guessed_format()?
                .into_dimensions()?;
            let part = MediaPart {
                attachment: id,
                mime: "image/png".into(),
                width,
                height,
                source: Source::Pdf { page: *page },
                data: None,
            };
            files.media_cache.insert(&part, png);
            parts.push(part);
        }
        return Ok(json!({"id":id,"pages":output.pages,"visual_content_included":visual,"text":output.text})
            .to_string());
    }
    ensure!(is_audio, "Unsupported binary file; use file_copy to process it in an environment");
    ensure!(audio_supported, "Current model does not advertise audio input; no audio sent");
    let options = audio.unwrap_or_default();
    let ms = |v: f64| -> Result<u64> {
        ensure!(v.is_finite() && (0.0..=86400.0).contains(&v), "Invalid audio time");
        Ok((v * 1000.0).round() as u64)
    };
    let start_ms = ms(options.start.unwrap_or_default())?;
    let end_ms = options.end.map(ms).transpose()?;
    let bytes = files.bytes(id).await?;
    let (data, duration) = tokio::task::spawn_blocking(move || audio_clip(bytes, start_ms, end_ms)).await??;
    let part = MediaPart {
        attachment: id,
        mime: "audio/wav".into(),
        width: 0,
        height: 0,
        source: Source::Audio { start_ms, end_ms, duration_ms: ms(duration)? },
        data: None,
    };
    files.media_cache.insert(&part, data);
    parts.push(part);
    Ok(json!({"id":id,"representation":"mono PCM WAV, at most 16 kHz","start_ms":start_ms,"duration_seconds":duration}).to_string())
}
fn audio_clip(bytes: Vec<u8>, start: u64, end: Option<u64>) -> Result<(Vec<u8>, f64)> {
    audio::prepare(bytes, start as f64 / 1000., end.map(|v| v as f64 / 1000.))
}

pub(crate) async fn hydrate(files: &Attachments, messages: &mut [Message], edge: Option<u32>) -> Result<()> {
    for message in messages {
        for part in &mut message.media {
            let id = part.attachment;
            let bytes = match part.source.clone() {
                Source::Attachment if files.previews.contains(id) => {
                    files.previews.get(id, &Source::Attachment).context("Preview released")?
                }
                Source::Attachment => {
                    let (bytes, mime, w, h) = files.model_image(id).await?;
                    part.mime = mime.into();
                    part.width = w;
                    part.height = h;
                    bytes
                }
                source => {
                    files.published(id).await?;
                    if let Some(bytes) = files.media_cache.get(id, &source) {
                        bytes
                    } else {
                        let data = files.bytes(id).await?;
                        let bytes = tokio::task::spawn_blocking(move || -> Result<Vec<u8>> {
                            match source {
                                Source::Image(spec) => Ok(image_input(&data, &spec)?.0),
                                Source::Audio { start_ms, end_ms, .. } => {
                                    Ok(audio_clip(data, start_ms, end_ms)?.0)
                                }
                                Source::Pdf { page } => {
                                    pdf::prepare(data, Some(&page.to_string()), "visual")?
                                        .images
                                        .pop()
                                        .context("Missing PDF page")
                                }
                                Source::Attachment => unreachable!(),
                            }
                        })
                        .await??;
                        files.media_cache.insert(part, bytes.clone());
                        bytes
                    }
                }
            };
            // Only alter the outbound projection. A later turn may allow full detail.
            let bytes = if let Some(edge) =
                edge.filter(|&n| !part.source.audio() && part.width.max(part.height) > n)
            {
                let (bytes, mime, w, h) = tokio::task::spawn_blocking(move || {
                    let img = attachments::decode_image(&bytes)?;
                    attachments::encode_image(img.resize(edge, edge, image::imageops::FilterType::Lanczos3))
                })
                .await??;
                ensure!(bytes.len() <= unum_proto::client::MAX_IMAGE_BYTES, "Resized image too large");
                part.mime = mime.into();
                part.width = w;
                part.height = h;
                bytes
            } else {
                bytes
            };
            part.data = Some(STANDARD.encode(bytes));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    async fn new_chat(db: &crate::db::Db) -> Result<Uuid> {
        let chat = Uuid::new_v4();
        sqlx::query(
            "INSERT INTO conversations(owner_id,id,title,created_at,updated_at) VALUES($1,$2,'media',0,0)",
        )
        .bind(db.owner.to_string())
        .bind(chat.to_string())
        .execute(&db.pool)
        .await?;
        Ok(chat)
    }

    #[tokio::test]
    async fn published_only_and_selections_survive_replay() -> Result<()> {
        let db = crate::db::Db::connect(&unum_test_db::fresh().await?).await?;
        let files = Attachments::new(db.clone(), Arc::new(object_store::memory::InMemory::new()));
        let mut data = std::io::Cursor::new(Vec::new());
        image::DynamicImage::new_rgba8(1000, 500).write_to(&mut data, image::ImageFormat::Png)?;
        let source = data.into_inner();
        let chat = new_chat(&db).await?;
        let photo = files.stage("frame.png", source.clone()).await?;
        let audio =
            files.stage("clip.flac", include_bytes!("attachments/samples/tone.flac").to_vec()).await?;
        let mut m = Message::user("untrusted media");
        let args =
            json!({"id":photo.id,"image":{"region":{"x":20,"y":5,"width":800,"height":400},"detail":"low"}});
        assert!(serde_json::from_value::<Read>(json!({"id":photo.id,"path":"test.png"})).is_err());
        assert!(select(&files, serde_json::from_value(args.clone())?, true, &mut m.media).await.is_err());
        let draft = files.stage_draft("draft.png", source.clone(), false).await?;
        let request = serde_json::from_value(json!({"id":draft.id}))?;
        assert!(select(&files, request, true, &mut m.media).await.is_err());
        for id in [photo.id, audio.id] {
            Attachments::publish(&mut *db.pool.acquire().await?, db.owner, chat, id).await?;
        }
        let clip = json!({"id":audio.id,"audio":{"start":0.45,"end":0.55}});
        assert!(select(&files, serde_json::from_value(clip.clone())?, false, &mut m.media).await.is_err());
        assert!(m.media.is_empty());
        select(&files, serde_json::from_value(args)?, true, &mut m.media).await?;
        select(&files, serde_json::from_value(clip)?, true, &mut m.media).await?;
        assert!(files.media_cache.get(photo.id, &m.media[0].source).is_some());
        files.media_cache.remove(photo.id);
        files.media_cache.remove(audio.id);
        let saved = serde_json::to_string(&m)?;
        let mut restored: Message = serde_json::from_str(&saved)?;
        hydrate(&files, std::slice::from_mut(&mut restored), None).await?;
        assert_eq!(serde_json::to_string(&restored)?, saved);
        let payload = |i: usize| STANDARD.decode(restored.media[i].data.as_ref().unwrap());
        let img = image::load_from_memory(&payload(0)?)?;
        assert_eq!((img.width(), img.height()), (512, 256));
        assert_eq!(&payload(1)?[..4], b"RIFF");
        let mut retry = m.clone();
        hydrate(&files, std::slice::from_mut(&mut retry), Some(318)).await?;
        let resized = &retry.media[0];
        assert_eq!((resized.width, resized.height), (318, 159));
        let img = image::load_from_memory(&STANDARD.decode(resized.data.as_ref().unwrap())?)?;
        assert_eq!((img.width(), img.height()), (318, 159));
        assert_eq!(retry.media[1].data, restored.media[1].data);
        let mut later = m.clone();
        hydrate(&files, std::slice::from_mut(&mut later), None).await?;
        assert_eq!(later.media[0].data, restored.media[0].data);
        assert_eq!(files.bytes(photo.id).await?, source);
        files.remove(photo.id).await?;
        assert!(files.media_cache.get(photo.id, &m.media[0].source).is_none());
        assert!(hydrate(&files, std::slice::from_mut(&mut m), None).await.is_err());
        Ok(())
    }
    #[tokio::test]
    async fn previews_live_only_as_long_as_their_run() -> Result<()> {
        let db = crate::db::Db::connect(&unum_test_db::fresh().await?).await?;
        let files = Attachments::new(db.clone(), Arc::new(object_store::memory::InMemory::new()));
        let mut data = std::io::Cursor::new(Vec::new());
        image::DynamicImage::new_rgb8(640, 320).write_to(&mut data, image::ImageFormat::Jpeg)?;
        let part = MediaPart {
            attachment: Uuid::new_v4(),
            mime: "image/jpeg".into(),
            width: 640,
            height: 320,
            source: Source::Attachment,
            data: None,
        };
        files.previews.insert(&part, data.into_inner());
        let mut message = Message::user("preview");
        message.media.push(part.clone());
        {
            let mut run = Previews::new(&files);
            run.track(&message.media);
            let mut seen = message.clone();
            hydrate(&files, std::slice::from_mut(&mut seen), Some(320)).await?;
            assert_eq!((seen.media[0].width, seen.media[0].height), (320, 160));
            assert!(seen.media[0].data.is_some());
            let rows: i64 =
                sqlx::query_scalar("SELECT COUNT(*) FROM attachments").fetch_one(&db.pool).await?;
            assert_eq!(rows, 0);
            assert!(files.accessible(part.attachment).await.is_err());
        }
        assert!(!files.previews.contains(part.attachment));
        assert!(hydrate(&files, std::slice::from_mut(&mut message), None).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn draft_text_is_readable_and_offset_stays_raw() -> Result<()> {
        let db = crate::db::Db::connect(&unum_test_db::fresh().await?).await?;
        let files = Attachments::new(db, Arc::new(object_store::memory::InMemory::new()));
        let text = "\u{d55c}\nsecond";
        let draft = files.stage_draft("draft.txt", text.as_bytes().to_vec(), true).await?;
        let mut parts = Vec::new();
        let args = json!({"id":draft.id});
        assert_eq!(select(&files, serde_json::from_value(args)?, false, &mut parts).await?, text);
        let offset = serde_json::from_value(json!({"id":draft.id,"offset":2}))?;
        assert_eq!(select(&files, offset, false, &mut parts).await?, "second");
        let tail = serde_json::from_value(json!({"id":draft.id,"text":{"tail":1}}))?;
        assert_eq!(select(&files, tail, false, &mut parts).await?, "[lines 2-2 of 2]\n2: second");
        let mixed = serde_json::from_value(json!({"id":draft.id,"offset":0,"text":{"tail":1}}))?;
        assert!(select(&files, mixed, false, &mut parts).await.is_err());
        assert!(parts.is_empty());
        Ok(())
    }

    #[test]
    fn text_schema() -> Result<()> {
        let validator = jsonschema::validator_for(&schema()).map_err(|e| anyhow::anyhow!("{e}"))?;
        let valid = |text: Value| validator.is_valid(&json!({"id":Uuid::nil(),"text":text}));
        assert!(valid(json!({"find":"word","context":0})));
        assert!(valid(json!({"tail":3})));
        assert!(!valid(json!({"tail":0})));
        assert!(!valid(json!({"find":""})));
        Ok(())
    }
}
