//! Inert preview of a bounded audio excerpt. No playback, external media
//! references, or allocations based on a declared duration or sample count.
use anyhow::{Context, Result, bail, ensure};
use image::{Rgba, RgbaImage};
use std::{
    io::{self, Cursor, Read, Seek, SeekFrom},
    time::{Duration, Instant},
};
use symphonia::{
    core::{
        codecs::audio::well_known::{CODEC_ID_AAC, CODEC_ID_FLAC, CODEC_ID_MP3},
        formats::{FormatReader, TrackType},
        io::{MediaSource, MediaSourceStream},
    },
    default::{
        formats::{AdtsReader, FlacReader, IsoMp4Reader, MpaReader},
        get_codecs,
    },
};
use unum_proto::client::{Attachment, MAX_FILE_BYTES};

pub(super) const MAX_INPUT: u64 = 4 * 1024 * 1024;
const MAX_FRAMES: usize = 480_000;
const MAX_PACKETS: usize = 1024;
const BARS: usize = 64;

pub(super) fn supported(file: &Attachment) -> bool {
    // Older uploads use application/octet-stream. The extension is a hint
    // only; choose the demuxer by signature and require decodable audio.
    file.size > 0
        && file.size <= MAX_FILE_BYTES as u64
        && (matches!(file.mime.as_str(), "audio/mpeg" | "audio/flac" | "audio/aac" | "audio/mp4")
            || (file.mime == "application/octet-stream"
                && file.name.rsplit_once('.').is_some_and(|(_, ext)| {
                    matches!(ext.to_ascii_lowercase().as_str(), "mp3" | "flac" | "aac" | "m4a")
                })))
}

// Also enforce the deadline during demuxer initialization and resync. A
// seekable container may request the same source range more than once.
struct Input<T> {
    cursor: Cursor<T>,
    remaining: usize,
    deadline: Instant,
}

impl<T: AsRef<[u8]>> Read for Input<T> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if self.remaining == 0 || Instant::now() >= self.deadline {
            return Err(io::ErrorKind::TimedOut.into());
        }
        let len = self.remaining.min(buf.len());
        let n = self.cursor.read(&mut buf[..len])?;
        self.remaining -= n;
        Ok(n)
    }
}

impl<T: AsRef<[u8]>> Seek for Input<T> {
    fn seek(&mut self, pos: SeekFrom) -> io::Result<u64> {
        let offset = self.cursor.seek(pos)?;
        if offset > self.cursor.get_ref().as_ref().len() as u64 {
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
        Ok(offset)
    }
}

impl<T: AsRef<[u8]> + Send + Sync> MediaSource for Input<T> {
    fn is_seekable(&self) -> bool {
        true
    }
    fn byte_len(&self) -> Option<u64> {
        self.cursor.byte_len()
    }
}

fn stream<'a>(data: impl AsRef<[u8]> + Send + Sync + 'a, deadline: Instant) -> MediaSourceStream<'a> {
    let source = Input { cursor: Cursor::new(data), remaining: 2 * MAX_INPUT as usize, deadline };
    MediaSourceStream::new(Box::new(source), Default::default())
}

fn reader(mut data: &[u8], deadline: Instant) -> Result<Box<dyn FormatReader + '_>> {
    // Skip, don't parse, ID3v2 (including embedded covers). The size is a
    // synchsafe integer excluding the header and optional v2.4 footer.
    if data.starts_with(b"ID3") {
        let header = data.get(..10).context("short ID3")?;
        let mut offset = 0;
        for &byte in &header[6..] {
            ensure!(byte < 128, "invalid ID3 length");
            offset = offset * 128 + usize::from(byte);
        }
        offset += if header[3] == 4 && header[5] & 16 != 0 { 20 } else { 10 };
        data = data.get(offset..).context("oversized ID3")?;
    }
    let opts = Default::default();
    match data {
        [0xff, b, ..] if b & 0xf6 == 0xf0 => Ok(Box::new(AdtsReader::try_new(stream(data, deadline), opts)?)),
        [0xff, b, ..] if b & 0xe6 == 0xe2 => Ok(Box::new(MpaReader::try_new(stream(data, deadline), opts)?)),
        [b'f', b'L', b'a', b'C', ..] => {
            // Keep only STREAMINFO. Don't let a run of tiny metadata blocks
            // turn into an unbounded collection of comments, seek points, etc.
            let mut info = data.get(..42).context("short FLAC")?.to_vec();
            ensure!(info[4] & 127 == 0 && info[5..8] == [0, 0, 34], "missing STREAMINFO");
            let mut last = info[4] & 128 != 0;
            data = &data[42..];
            for _ in 0..64 {
                if last {
                    break;
                }
                let header = data.get(..4).context("short FLAC block")?;
                last = header[0] & 128 != 0;
                let size = u32::from_be_bytes([0, header[1], header[2], header[3]]) as usize;
                data = data.get(4 + size..).context("oversized FLAC block")?;
            }
            ensure!(last, "too many FLAC blocks");
            info[4] |= 128;
            info.extend_from_slice(data);
            let mss = stream(info, deadline);
            Ok(Box::new(FlacReader::try_new(mss, opts)?))
        }
        _ if data.get(4..8) == Some(b"ftyp") => {
            // Accept ordinary, self-contained M4A only. Require bounded index
            // tables and exclude fragmented files (trun sample runs).
            let mut rest = data;
            let mut movie = false;
            for _ in 0..32 {
                if rest.is_empty() {
                    break;
                }
                let header = rest.get(..8).context("short atom")?;
                let size = u32::from_be_bytes(header[..4].try_into()?) as usize;
                ensure!((8..=rest.len()).contains(&size), "invalid atom size");
                match &header[4..] {
                    b"moov" if !movie && size <= 256 * 1024 => movie = true,
                    b"ftyp" if size <= 1024 => (),
                    b"free" | b"skip" | b"wide" | b"mdat" => (),
                    _ => bail!("unsupported audio container"),
                }
                rest = &rest[size..];
            }
            ensure!(movie && rest.is_empty(), "incomplete audio container");
            Ok(Box::new(IsoMp4Reader::try_new(stream(data, deadline), opts)?))
        }
        _ => bail!("unsupported audio"),
    }
}

pub(super) fn render(data: &[u8]) -> Result<RgbaImage> {
    ensure!(data.len() as u64 <= MAX_INPUT, "oversized audio");
    let deadline = Instant::now() + Duration::from_secs(2);
    let mut format = reader(data, deadline)?;
    ensure!(format.tracks().len() == 1, "expected one track");
    let track = format.default_track(TrackType::Audio).context("missing audio")?;
    let id = track.id;
    let params = track.codec_params.as_ref().and_then(|p| p.audio()).context("missing codec")?;
    ensure!(params.channels.as_ref().is_none_or(|c| c.count() <= 2), "not mono/stereo");
    // Bound work *before* decoding, even if trim metadata would discard
    // all the output. FLAC's decoder uses STREAMINFO to size its buffer.
    let (packet_frames, packet_bytes) = match params.codec {
        CODEC_ID_MP3 => (1152, 4096),
        CODEC_ID_AAC => (1024, 8192),
        CODEC_ID_FLAC => (65535, 512 * 1024),
        _ => bail!("unsupported audio codec"),
    };
    let options = symphonia::core::codecs::audio::AudioDecoderOptions::default().gapless(false);
    let mut decoder = get_codecs().make_audio_decoder(params, &options)?;
    let mut samples = Vec::<f32>::new();
    let mut remaining_bytes = MAX_INPUT as usize;
    let mut peaks = Vec::with_capacity(MAX_FRAMES);
    for _ in 0..MAX_PACKETS {
        if peaks.len() + packet_frames > MAX_FRAMES || remaining_bytes == 0 {
            break;
        }
        ensure!(Instant::now() < deadline, "audio budget exhausted");
        let Some(packet) = format.next_packet()? else { break };
        // A container may point repeatedly to the same bytes.
        ensure!(packet.track_id == id && packet.data.len() <= packet_bytes, "invalid audio packet");
        if packet.data.len() > remaining_bytes {
            break;
        }
        remaining_bytes -= packet.data.len();
        ensure!(Instant::now() < deadline, "audio budget exhausted");
        let buf = decoder.decode(&packet)?;
        let channels = buf.spec().channels().count();
        ensure!((1..=2).contains(&channels) && buf.frames() <= packet_frames, "invalid audio frame");
        buf.copy_to_vec_interleaved(&mut samples);
        for frame in samples.chunks_exact(channels) {
            peaks.push(frame.iter().map(|s| s.abs()).fold(0.0f32, f32::max));
        }
    }
    ensure!(Instant::now() < deadline && peaks.len() >= BARS, "no audio preview");
    let mut image = RgbaImage::new(320, 160);
    for i in 0..BARS {
        let bucket = &peaks[i * peaks.len() / BARS..(i + 1) * peaks.len() / BARS];
        let peak = bucket.iter().copied().fold(0.0f32, f32::max);
        let h = (peak.min(1.0) * 79.0).round() as u32 + 1;
        for y in 80 - h..80 + h {
            for x in 1..5 {
                image.put_pixel(i as u32 * 5 + x, y, Rgba([54, 137, 212, 255]));
            }
        }
    }
    Ok(image)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        attachments::{Attachments, Objects},
        db::Db,
    };
    use std::sync::Arc;

    // Generated fixtures: mono 16 kHz; 320 ms silence then 320 ms of a
    // 440 Hz sine at 80% amplitude. Tests and production need no encoder.
    const SAMPLES: [(&str, &[u8]); 4] = [
        ("tone.MP3", include_bytes!("samples/tone.mp3")),
        ("tone.flac", include_bytes!("samples/tone.flac")),
        ("tone.aac", include_bytes!("samples/tone.aac")),
        ("tone.m4a", include_bytes!("samples/tone.m4a")),
    ];

    #[tokio::test]
    async fn compressed_audio_tracks_actual_amplitude_and_attachment_lifecycle() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let a = Attachments::new(db, Arc::new(object_store::memory::InMemory::new()));
        for (name, data) in SAMPLES {
            let id = a.upload(name, data.to_vec()).await?.id;
            let png = a.thumbnail(id).await.with_context(|| name)?;
            let image = image::load_from_memory(&png)?.into_rgba8();
            assert_eq!(image.dimensions(), (320, 160));
            // Silence has only the central baseline. The tone fills most of the bar.
            assert_eq!(image.get_pixel(42, 79)[3], 255, "{name}");
            assert_eq!(image.get_pixel(42, 40)[3], 0, "{name}");
            assert_eq!(image.get_pixel(252, 40)[3], 255, "{name}");
            assert_eq!(a.bytes(id).await?, data);
            assert_eq!(
                a.store.get(&Objects::new(a.db.owner, id, false).thumbnail).await?.bytes().await?,
                png
            );
            assert!(a.discard(id).await?);
            assert!(a.thumbnail(id).await.is_err());
            assert!(a.store.head(&Objects::new(a.db.owner, id, false).thumbnail).await.is_err());
        }
        Ok(())
    }

    #[tokio::test]
    async fn large_audio_is_range_read_and_stops_before_the_end() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let a = Attachments::new(db, Arc::new(object_store::memory::InMemory::new()));
        let mut long = SAMPLES[2].1.repeat(64);
        // The decoder must not reach this tail. render() also rejects inputs
        // larger than MAX_INPUT, so a full-object read cannot pass this test.
        long.resize(MAX_INPUT as usize + 1, 0);
        let id = a.stage("large.aac", long).await?.id;
        assert!(a.thumbnail(id).await.is_ok());
        Ok(())
    }

    #[test]
    fn rejects_bad_lengths_oversized_input_and_playlists() {
        for data in [
            b"#EXTM3U\nhttps://example.invalid".as_slice(),
            b"ID3\x04\0\0\x7f\x7f\x7f\x7f",
            b"fLaC",
            b"\0\0\0\x08ftyp\0\0\0\x08moof",
        ] {
            assert!(render(data).is_err());
        }
        let mut long = SAMPLES[0].1.to_vec();
        long.resize(MAX_INPUT as usize + 1, 0);
        assert!(render(&long).is_err());
    }
}
