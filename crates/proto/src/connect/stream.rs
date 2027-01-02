//! Frames after the UCO1 prefix on authenticated TLS. Kinds 9 and 10 are native-only.
use std::fmt;

pub const PUSH_ID: u32 = u32::MAX;
const HEADER: usize = 9;
pub const MAX_PAYLOAD: usize = 65536;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(u8)]
pub enum Kind {
    Open = 1,
    Data = 2,
    Finish = 3,
    Cancel = 4,
    Response = 5,
    Failure = 6,
    Text = 7,
    Binary = 8,
    PushRequest = 9,
    PushReply = 10,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Error {
    InvalidHeader,
    Truncated,
    Closed,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Connect stream: {self:?}")
    }
}
impl std::error::Error for Error {}

impl Kind {
    fn validate(self, id: u32, len: usize) -> Result<(), Error> {
        if (matches!(self, Self::PushRequest | Self::PushReply) != (id == PUSH_ID))
            || (self == Self::PushRequest && !matches!(len, 6 | 7))
            || (self == Self::PushReply && !matches!(len, 6 | 8 | 11))
            || id == 0
            || len > MAX_PAYLOAD
            || (matches!(self, Self::Finish | Self::Cancel) && len != 0)
        {
            return Err(Error::InvalidHeader);
        }
        Ok(())
    }
}

#[derive(Clone, Eq, PartialEq)]
pub struct Frame {
    pub kind: Kind,
    pub id: u32,
    pub payload: Vec<u8>,
}

impl fmt::Debug for Frame {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Frame")
            .field("kind", &self.kind)
            .field("len", &self.payload.len())
            .finish_non_exhaustive()
    }
}

impl Frame {
    fn validate_body(&self) -> Result<(), Error> {
        match (self.kind, self.payload.as_slice()) {
            (Kind::PushRequest, b"enable" | b"disable")
            | (Kind::PushReply, b"disabled" | b"unavailable" | b"denied") => Ok(()),
            (Kind::PushRequest | Kind::PushReply, _) => Err(Error::InvalidHeader),
            _ => Ok(()),
        }
    }

    pub fn encode(&self) -> Result<Vec<u8>, Error> {
        self.kind.validate(self.id, self.payload.len())?;
        self.validate_body()?;
        let mut out = Vec::with_capacity(HEADER + self.payload.len());
        out.push(self.kind as u8);
        out.extend(self.id.to_be_bytes());
        out.extend((self.payload.len() as u32).to_be_bytes());
        out.extend_from_slice(&self.payload);
        Ok(out)
    }

    fn from_header(header: [u8; HEADER]) -> Result<Self, Error> {
        let [tag, a, b, c, d, e, f, g, h] = header;
        let kind = match tag {
            1 => Kind::Open,
            2 => Kind::Data,
            3 => Kind::Finish,
            4 => Kind::Cancel,
            5 => Kind::Response,
            6 => Kind::Failure,
            7 => Kind::Text,
            8 => Kind::Binary,
            9 => Kind::PushRequest,
            10 => Kind::PushReply,
            _ => return Err(Error::InvalidHeader),
        };
        let id = u32::from_be_bytes([a, b, c, d]);
        let len = u32::from_be_bytes([e, f, g, h]) as usize;
        kind.validate(id, len)?;
        Ok(Self { kind, id, payload: vec![0; len] })
    }
}

/// Retains only one header and one validated body. Errors and EOF are terminal.
#[derive(Default)]
pub struct Decoder {
    header: [u8; HEADER],
    pending: Option<Frame>,
    filled: usize,
    closed: bool,
}

impl Decoder {
    pub fn feed(&mut self, mut input: &[u8]) -> Result<Vec<Frame>, Error> {
        if self.closed {
            return Err(Error::Closed);
        }
        let mut frames = Vec::new();
        while !input.is_empty() {
            if self.pending.is_none() {
                let n = input.len().min(HEADER - self.filled);
                self.header[self.filled..self.filled + n].copy_from_slice(&input[..n]);
                self.filled += n;
                input = &input[n..];
                if self.filled < HEADER {
                    break;
                }
                self.closed = true;
                self.pending = Some(Frame::from_header(self.header)?);
                self.closed = false;
                self.filled = 0;
            }
            let frame = self.pending.as_mut().unwrap();
            let n = input.len().min(frame.payload.len() - self.filled);
            frame.payload[self.filled..self.filled + n].copy_from_slice(&input[..n]);
            self.filled += n;
            input = &input[n..];
            if self.filled == frame.payload.len() {
                self.closed = true;
                frame.validate_body()?;
                self.closed = false;
                frames.push(self.pending.take().unwrap());
                self.filled = 0;
            }
        }
        Ok(frames)
    }

    pub fn finish(&mut self) -> Result<(), Error> {
        if self.closed {
            return Err(Error::Closed);
        }
        self.closed = true;
        if self.pending.take().is_some() || self.filled != 0 {
            return Err(Error::Truncated);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use Kind::*;

    // The largest application ID leaves the native channel reserved.
    const GOLDEN: &[u8] = &[
        1, 1, 2, 3, 4, 0, 0, 0, 2, 0, 255, 2, 255, 255, 255, 254, 0, 0, 0, 1, 128, 3, 0, 0, 0, 1, 0, 0, 0, 0,
        4, 0, 0, 0, 2, 0, 0, 0, 0, 5, 0, 0, 0, 3, 0, 0, 0, 0, 6, 0, 0, 0, 4, 0, 0, 0, 1, 42, 7, 0, 0, 0, 5,
        0, 0, 0, 1, 254, 8, 0, 0, 0, 6, 0, 0, 0, 2, 171, 205,
    ];

    #[test]
    fn golden_at_every_split() {
        let expected = [
            (Open, 0x01020304, vec![0, 255]),
            (Data, u32::MAX - 1, vec![128]),
            (Finish, 1, vec![]),
            (Cancel, 2, vec![]),
            (Response, 3, vec![]),
            (Failure, 4, vec![42]),
            (Text, 5, vec![254]),
            (Binary, 6, vec![171, 205]),
        ]
        .map(|(kind, id, payload)| Frame { kind, id, payload });
        assert_eq!(expected.iter().flat_map(|f| f.encode().unwrap()).collect::<Vec<_>>(), GOLDEN);
        for i in 0..=GOLDEN.len() {
            let mut d = Decoder::default();
            let mut frames = d.feed(&GOLDEN[..i]).unwrap();
            frames.extend(d.feed(&GOLDEN[i..]).unwrap());
            d.finish().unwrap();
            assert_eq!(frames, expected);
        }
        assert!(!format!("{:?}", expected[7]).contains("171"));
    }

    #[test]
    fn invalid_or_partial_is_terminal() {
        for header in [
            [0, 0, 0, 0, 1, 0, 0, 0, 0],
            [9, 0, 0, 0, 1, 0, 0, 0, 0],
            [1, 0, 0, 0, 0, 0, 0, 0, 0],
            [2, 0, 0, 0, 1, 0, 1, 0, 1],
            [3, 0, 0, 0, 1, 0, 0, 0, 1],
            [4, 0, 0, 0, 1, 0, 0, 0, 1],
        ] {
            let mut d = Decoder::default();
            assert_eq!(d.feed(&header), Err(Error::InvalidHeader));
            assert_eq!(d.feed(GOLDEN), Err(Error::Closed));
            assert!(d.finish().is_err());
        }
        for i in 1..11 {
            let mut d = Decoder::default();
            assert!(d.feed(&GOLDEN[..i]).unwrap().is_empty());
            assert_eq!(d.finish(), Err(Error::Truncated));
            assert!(d.feed(GOLDEN).is_err());
        }
    }

    #[test]
    fn native_control_rejects_registration_credentials() {
        let mut payload = vec![255; 112];
        payload[16..80].fill(b'a');
        let mut bytes = vec![PushReply as u8];
        bytes.extend(PUSH_ID.to_be_bytes());
        bytes.extend(112u32.to_be_bytes());
        bytes.extend_from_slice(&payload);
        assert_eq!(Frame { kind: PushReply, id: PUSH_ID, payload }.encode(), Err(Error::InvalidHeader));
        assert_eq!(Decoder::default().feed(&bytes), Err(Error::InvalidHeader));
    }

    #[test]
    fn native_control_is_closed_and_redacted() {
        for (kind, payload) in [
            (PushRequest, &b"enable"[..]),
            (PushRequest, b"disable"),
            (PushReply, b"disabled"),
            (PushReply, b"denied"),
            (PushReply, b"unavailable"),
        ] {
            let mut f = Frame { kind, id: PUSH_ID, payload: payload.to_vec() };
            let mut bytes = f.encode().unwrap();
            for i in 0..=bytes.len() {
                let mut d = Decoder::default();
                let mut got = d.feed(&bytes[..i]).unwrap();
                got.extend(d.feed(&bytes[i..]).unwrap());
                assert_eq!(got.as_slice(), std::slice::from_ref(&f));
                d.finish().unwrap();
            }
            assert!(!format!("{f:?}").contains("255"));
            bytes[HEADER] = b'A';
            let mut d = Decoder::default();
            assert_eq!(d.feed(&bytes), Err(Error::InvalidHeader));
            assert_eq!(d.feed(&[]), Err(Error::Closed));
            f.id = 1;
            assert!(f.encode().is_err());
        }
        assert!(Frame { kind: Open, id: PUSH_ID, payload: vec![] }.encode().is_err());
        assert!(Frame { kind: PushRequest, id: PUSH_ID, payload: b"enable id".to_vec() }.encode().is_err());
    }

    #[test]
    fn limits() {
        let mut f = Frame { kind: Data, id: 1, payload: vec![42; 65536] };
        let bytes = f.encode().unwrap();
        assert_eq!(&bytes[5..9], &[0, 1, 0, 0]);
        let mut d = Decoder::default();
        let frames: Vec<_> = bytes.chunks(1).flat_map(|chunk| d.feed(chunk).unwrap()).collect();
        d.finish().unwrap();
        assert_eq!(frames.first(), Some(&f));
        f.payload.push(1);
        assert!(f.encode().is_err());
        f.payload.truncate(1);
        for kind in [Finish, Cancel] {
            f.kind = kind;
            assert!(f.encode().is_err());
        }
        f.kind = Data;
        f.id = 0;
        assert!(f.encode().is_err());
    }
}
