//! Decode an in-memory excerpt to mono PCM16 WAV. Never size the output from container metadata.
use anyhow::{Context, Result, bail, ensure};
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
        get_codecs, get_probe,
    },
};

const MAX_INPUT: usize = unum_proto::client::MAX_FILE_BYTES;
const MAX_SECONDS: u32 = 300;
const MAX_RATE: u32 = 16_000;
const MAX_DECODED_FRAMES: usize = 60_000_000;
const MAX_PACKETS: usize = 100_000;

// Follow the same restricted container handling as attachments/waveform.rs.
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
    let source = Input { cursor: Cursor::new(data), remaining: 2 * MAX_INPUT, deadline };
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
                    b"moov" if !movie && size <= 1024 * 1024 => movie = true,
                    b"ftyp" if size <= 1024 => (),
                    b"free" | b"skip" | b"wide" | b"mdat" => (),
                    _ => bail!("unsupported audio container"),
                }
                rest = &rest[size..];
            }
            ensure!(movie && rest.is_empty(), "incomplete audio container");
            Ok(Box::new(IsoMp4Reader::try_new(stream(data, deadline), opts)?))
        }
        _ if data.starts_with(b"RIFF") && data.get(8..12) == Some(b"WAVE") => {
            Ok(get_probe().probe(&Default::default(), stream(data, deadline), opts, Default::default())?)
        }
        _ => bail!("unsupported audio"),
    }
}

/// Select [start, end) in seconds. With no end, return at most five minutes.
/// Decode sequentially so that imprecise seeks cannot shift the selected audio.
pub(super) fn prepare(bytes: Vec<u8>, start: f64, end: Option<f64>) -> Result<(Vec<u8>, f64)> {
    ensure!(bytes.len() <= MAX_INPUT, "audio input too large");
    ensure!(start.is_finite() && start >= 0.0, "invalid audio start");
    let end = end.unwrap_or(start + f64::from(MAX_SECONDS));
    ensure!(
        end.is_finite() && end > start && end <= start + f64::from(MAX_SECONDS),
        "audio end must be after start and within {MAX_SECONDS} seconds"
    );
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut format = reader(&bytes, deadline)?;
    ensure!(format.tracks().len() == 1, "expected one audio track");
    let track = format.default_track(TrackType::Audio).context("missing audio")?;
    let id = track.id;
    let params = track.codec_params.as_ref().and_then(|p| p.audio()).context("missing audio codec")?;
    ensure!(params.channels.as_ref().is_none_or(|c| c.count() <= 2), "expected mono or stereo");
    ensure!(params.max_frames_per_packet.is_none_or(|n| n <= 65536), "oversized audio block");
    let (max_frames, max_bytes): (usize, usize) = match params.codec {
        CODEC_ID_MP3 => (1152, 4096),
        CODEC_ID_AAC => (1024, 8192),
        CODEC_ID_FLAC => (65535, 512 * 1024),
        _ if bytes.starts_with(b"RIFF") => (65536, 1024 * 1024),
        _ => bail!("unsupported audio codec"),
    };
    let mut decoder = get_codecs().make_audio_decoder(params, &Default::default())?;
    let mut samples = Vec::<i16>::new();
    let mut excerpt = None;
    let mut remaining = MAX_INPUT;
    let mut position = 0;
    let mut packets = 0;
    loop {
        ensure!(Instant::now() < deadline && packets < MAX_PACKETS, "audio decode budget exhausted");
        let Some(packet) = format.next_packet()? else { break };
        packets += 1;
        ensure!(
            packet.track_id == id && packet.data.len() <= max_bytes.min(remaining),
            "invalid audio packet"
        );
        remaining -= packet.data.len();
        let buf = decoder.decode(&packet)?;
        let rate = buf.spec().rate();
        let channels = buf.spec().channels().count();
        ensure!((8000..=192000).contains(&rate) && (1..=2).contains(&channels), "unsupported audio format");
        ensure!(
            buf.frames() <= max_frames && position + buf.frames() <= MAX_DECODED_FRAMES,
            "audio decode limit exceeded; select an earlier segment"
        );
        let clip = excerpt.get_or_insert_with(|| Excerpt::new(rate, start, end));
        ensure!(clip.rate == rate, "audio sample rate changed");
        let next = position + buf.frames();
        if next > clip.first {
            buf.copy_to_vec_interleaved(&mut samples);
            let from = clip.first.saturating_sub(position);
            let to = next.min(clip.stop) - position;
            for frame in samples[from * channels..to * channels].chunks_exact(channels) {
                clip.push(frame);
            }
        }
        position = next;
        if position >= clip.stop {
            break;
        }
    }
    ensure!(Instant::now() < deadline, "audio decode timed out");
    excerpt.context("no decoded audio")?.finish()
}

struct Excerpt {
    rate: u32,
    first: usize,
    stop: usize,
    wav: Vec<u8>,
    sum: i64,
    weight: u32,
}

impl Excerpt {
    fn new(rate: u32, start: f64, end: f64) -> Self {
        let frame = |time: f64| (time * f64::from(rate)).round() as usize;
        let first = frame(start);
        let stop = frame(end).min(first.saturating_add((MAX_SECONDS * rate) as usize));
        Self { rate, first, stop, wav: vec![0; 44], sum: 0, weight: 0 }
    }

    // Average each output interval, splitting boundary frames proportionally.
    // Carry the fractional interval across packets, including for 44.1 kHz.
    fn push(&mut self, frame: &[i16]) {
        let mono = frame.iter().copied().map(i64::from).sum::<i64>() / frame.len() as i64;
        let mut left = self.rate.min(MAX_RATE);
        while left > 0 {
            let n = left.min(self.rate - self.weight);
            self.sum += mono * i64::from(n);
            self.weight += n;
            left -= n;
            if self.weight == self.rate {
                self.flush();
            }
        }
    }

    fn flush(&mut self) {
        let sample = (self.sum / i64::from(self.weight)) as i16;
        self.wav.extend_from_slice(&sample.to_le_bytes());
        self.sum = 0;
        self.weight = 0;
    }

    fn finish(mut self) -> Result<(Vec<u8>, f64)> {
        if self.weight > 0 {
            self.flush();
        }
        let len = (self.wav.len() - 44) as u32;
        ensure!(len > 0, "no audio in requested segment");
        let rate = self.rate.min(MAX_RATE);
        let mut header = &mut self.wav[..44];
        use std::io::Write;
        header.write_all(b"RIFF")?;
        header.write_all(&(36 + len).to_le_bytes())?;
        header.write_all(b"WAVEfmt \x10\0\0\0\x01\0\x01\0")?;
        header.write_all(&rate.to_le_bytes())?;
        header.write_all(&(rate * 2).to_le_bytes())?;
        header.write_all(b"\x02\0\x10\0data")?;
        header.write_all(&len.to_le_bytes())?;
        Ok((self.wav, f64::from(len / 2) / f64::from(rate)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const FLAC: &[u8] = include_bytes!("../attachments/samples/tone.flac");

    #[test]
    fn compressed_audio_selects_tone_after_silence() -> Result<()> {
        for data in [
            FLAC,
            include_bytes!("../attachments/samples/tone.aac"),
            include_bytes!("../attachments/samples/tone.m4a"),
            include_bytes!("../attachments/samples/tone.mp3"),
        ] {
            let (wav, duration) = prepare(data.to_vec(), 0.45, Some(0.55))?;
            assert_eq!(duration, 0.1);
            assert_eq!(wav.len(), 44 + 3200);
            assert_eq!(&wav[..4], b"RIFF");
            assert_eq!(&wav[8..16], b"WAVEfmt ");
            assert_eq!(&wav[24..28], &16_000u32.to_le_bytes());
            assert_eq!(&wav[40..44], &3200u32.to_le_bytes());
            assert!(wav[44..].as_chunks::<2>().0.iter().any(|s| i16::from_le_bytes(*s) > 1000));
        }
        Ok(())
    }

    #[test]
    fn wav_round_trip_clamps_to_eof() -> Result<()> {
        let (wav, _) = prepare(FLAC.to_vec(), 0.0, None)?;
        let (tail, duration) = prepare(wav.clone(), 0.5, Some(2.0))?;
        assert_eq!(&tail[44..], &wav[44 + 16000..]);
        assert_eq!(duration, 0.14);
        assert!(prepare(wav, 1.0, None).is_err());
        Ok(())
    }

    #[test]
    fn fractional_downsampling_preserves_stereo_average() -> Result<()> {
        let mut excerpt = Excerpt::new(44100, 0.0, 1.0);
        for _ in 0..44100 {
            excerpt.push(&[-1000, 3000]);
        }
        let (wav, duration) = excerpt.finish()?;
        assert_eq!(duration, 1.0);
        assert_eq!(wav.len(), 44 + 32000);
        assert!(wav[44..].as_chunks::<2>().0.iter().all(|s| *s == 1000i16.to_le_bytes()));
        Ok(())
    }

    #[test]
    fn invalid_ranges_and_bad_input_fail() {
        for (start, end) in [
            (-1.0, None),
            (f64::NAN, None),
            (0.0, Some(f64::INFINITY)),
            (0.0, Some(0.0)),
            (0.5, Some(0.1)),
            (0.0, Some(301.0)),
        ] {
            assert!(prepare(FLAC.to_vec(), start, end).is_err());
        }
        assert!(prepare(b"not audio".to_vec(), 0.0, None).is_err());
        assert!(prepare(b"fLaC".to_vec(), 0.0, None).is_err());
    }
}
